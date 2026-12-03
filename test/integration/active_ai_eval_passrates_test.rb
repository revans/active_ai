require "test_helper"
require "active_ai/eval"
require "tmpdir"

# Pass rates over time: each run compared with the last baseline, and a change only counts when it is bigger than chance.
class ActiveAIEvalPassratesTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper
  Passrates = ActiveAI::Eval::Passrates

  setup do
    @dir = Dir.mktmpdir
    @created = []
  end

  teardown { @created.each { |klass| Minitest::Runnable.runnables.delete(klass) } }

  # ── the arithmetic, worked by hand ──────────────────────────────────────────────────────────

  test "Fisher's exact test, against values worked out by hand from the hypergeometric" do
    assert_equal Rational(4, 9), Passrates.fisher(5, 5, 3, 5), "3/5 against 5/5: (56 + 56) / 252"
    assert_equal Rational(101, 92_378), Passrates.fisher(9, 10, 1, 10), "1/10 against 9/10: 202 / 184756"
    assert_equal Rational(1, 126), Passrates.fisher(5, 5, 0, 5), "0/5 against 5/5: 2 / 252"
    assert_equal 1, Passrates.fisher(4, 5, 4, 5), "the same rate cannot be told apart"
    assert_equal Passrates.fisher(5, 5, 3, 5), Passrates.fisher(3, 5, 5, 5), "the order does not matter"
  end

  test "how low a result must be to register: at 5 runs against 5/5 only 1/5 or lower, at 3 against 3/3 nothing" do
    assert_equal 1, Passrates.highest_visible_drop(5, 5, 5)
    assert_nil Passrates.highest_visible_drop(3, 3, 3), "no result at 3 runs can register a drop from 3/3"
    assert_nil Passrates.highest_visible_drop(0, 5, 5), "nothing is below 0%"
  end

  # ── the review ──────────────────────────────────────────────────────────────────────────────

  def measure(passed:, answered: 5, eval: "RefundEval: late", variant: nil, model: "claude-x", requests: [ "r1" ], no_answer: 0)
    Passrates::Measure.new(eval: eval, variant: variant, model: model, passed: passed, answered: answered, no_answer: no_answer, requests: requests)
  end

  def measured(*items) = Passrates::Measured.new.tap { |set| items.each { |item| set.add(item) } }
  def review(*items, **options) = Passrates::Review.new(measured(*items), Passrates::Baseline.new(@dir), **options)
  def baseline_lines = Passrates::Baseline.new(@dir).lines
  def kinds(result) = result.verdicts.map(&:kind)

  test "the first run has nothing to compare with, and BASELINE=1 writes it down" do
    first = review(measure(passed: 5))
    assert_equal [ :first ], kinds(first)
    assert_match "no earlier baseline", first.to_s
    assert_empty baseline_lines

    review(measure(passed: 5), record: true, note: "before the prompt change")
    assert_equal [ [ 5, 5, "before the prompt change", [ "r1" ] ] ], baseline_lines.map { |line| line.values_at("passed", "answered", "note", "requests") }
  end

  test "a drop that chance explains is 'within noise', says how low it would have to go, and does not fail" do
    review(measure(passed: 5), record: true)

    result = review(measure(passed: 3))

    assert_equal [ :noise ], kinds(result)
    refute result.failed?
    assert_match "within noise at 5 runs (p=0.444; same request)", result.to_s
    assert_match "a drop would register at 1/5 or lower", result.to_s
    assert_match "cannot tell the two apart, not that nothing changed", result.to_s
  end

  test "a drop bigger than chance is a REGRESSION and fails; recording that run does not" do
    review(measure(passed: 9, answered: 10), record: true)

    result = review(measure(passed: 1, answered: 10))
    assert_equal [ :regression ], kinds(result)
    assert result.failed?
    assert_match "REGRESSION (p=0.001", result.to_s

    refute review(measure(passed: 1, answered: 10), record: true).failed?, "recording is the decision to accept it"
  end

  test "a rise bigger than chance is an improvement and does not fail" do
    review(measure(passed: 1, answered: 10), record: true)

    result = review(measure(passed: 9, answered: 10))

    assert_equal [ :improvement ], kinds(result)
    refute result.failed?
  end

  test "it says whether the request changed, so a prompt change is not mistaken for model drift" do
    review(measure(passed: 9, answered: 10, requests: [ "old" ]), record: true)

    assert_match "the request changed since then", review(measure(passed: 1, answered: 10, requests: [ "new" ])).to_s
    assert_match "same request", review(measure(passed: 1, answered: 10, requests: [ "old" ])).to_s
  end

  test "a line with no request fingerprint does not claim the request changed" do
    review(measure(passed: 9, answered: 10, requests: []), record: true)

    assert_match "request not fingerprinted", review(measure(passed: 9, answered: 10, requests: [ "r1" ])).to_s
  end

  test "the comparison is against the newest line for the same eval, variant and model, and earlier ones are listed" do
    [ 5, 4, 5 ].each { |passed| review(measure(passed: passed), record: true) }
    review(measure(passed: 0, model: "other-model"), record: true)
    review(measure(passed: 0, variant: "v2"), record: true)

    text = review(measure(passed: 5)).to_s

    assert_match "5/5 (100%) now, 5/5 (100%) on", text, "the newest line for this model and variant, not the other model's 0/5"
    assert_match "earlier: 5/5, 4/5", text
  end

  test "runs the provider never answered are not scores: they are left out, and an eval with none is skipped" do
    result = review(measure(passed: 0, answered: 0, no_answer: 5), record: true)

    assert_equal [ :none ], kinds(result)
    assert_match "no answered runs", result.to_s
    assert_empty baseline_lines
  end

  test "a comparison (variants) reports and never fails; a replay is never recorded" do
    review(measure(passed: 9, answered: 10), record: true)

    refute review(measure(passed: 1, answered: 10), comparing: true).failed?

    replay = review(measure(passed: 1, answered: 10), record: true, replaying: true)
    assert replay.failed?, "a replayed recording that regressed is still a regression"
    assert_equal 1, baseline_lines.size, "but a replay writes nothing"
    assert_match "never recorded", replay.to_s
  end

  test "the file is append-only and a line that is not JSON is skipped" do
    review(measure(passed: 5), record: true)
    first = File.read(File.join(@dir, "passrates.jsonl"))
    review(measure(passed: 4), record: true)
    File.open(File.join(@dir, "passrates.jsonl"), "a") { |file| file.puts "{ broken" }

    assert File.read(File.join(@dir, "passrates.jsonl")).start_with?(first)
    assert_equal 2, baseline_lines.size
  end

  # ── what an eval run measures ───────────────────────────────────────────────────────────────

  test "an eval run measures passes over answered runs, with the model and the request fingerprints" do
    builder = self
    agent = Class.new do
      def initialize(message:, **) = (@message = message)
      define_method(:generate) { builder.build_ai_response(text: @message) }
      private

      def build_params = { messages: [ { role: "user", content: @message } ] }
    end
    klass = Class.new(ActiveAI::Eval) { define_singleton_method(:name) { "MeasureEval" } }
    klass.agent agent
    klass.record_path = File.join(@dir, "runs.jsonl")
    klass.eval("says", runs: 4, pass_rate: 0.0) do
      @n = (@n || 0) + 1
      raise ActiveAI::ProviderError.new("down", status: 500) if @n == 3
      assert_contains ask(message: @n == 2 ? "nope" : "ok"), "ok"
    end
    @created << klass
    previous = ENV.values_at("RUN", "EVAL_MODEL")
    ENV["RUN"] = "1"
    ENV["EVAL_MODEL"] = "claude-x"
    ActiveAI::Eval.reset_measured

    klass.new("test_eval_says").run

    items = []
    ActiveAI::Eval.measured.each { |item| items << item }
    assert_equal 1, items.size
    item = items.first
    assert_equal [ "MeasureEval: says", nil, "claude-x" ], [ item.eval, item.variant, item.model ]
    assert_equal [ 2, 3, 1 ], [ item.passed, item.answered, item.no_answer ], "two passed, one failed, one the provider never answered"
    assert_equal 2, item.requests.size, "one fingerprint per distinct request: \"ok\" and \"nope\""
  ensure
    ENV["RUN"], ENV["EVAL_MODEL"] = previous
    ActiveAI::Eval.reset_measured
  end
end
