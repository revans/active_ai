require "test_helper"
require "active_ai/eval"
require "tmpdir"

# REPLAY=1: score the answers an earlier run recorded, with no model call.
class ActiveAIEvalReplayTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper

  # Answers from a script, and a request fingerprint that follows the message (build_params is what the fingerprint reads).
  class ReplayAgent
    class << self
      attr_accessor :script, :calls, :generated, :builder
    end

    def initialize(message:, **) = (@message = message; self.class.calls += 1)

    def generate
      self.class.generated += 1
      self.class.builder.build_ai_response(text: self.class.script[(self.class.calls - 1) % self.class.script.size], raw: [ { "id" => "m#{self.class.calls}" } ])
    end

    private

    def build_params = { model: "m", system: "s", messages: [ { role: "user", content: @message } ] }
  end

  setup do
    ReplayAgent.calls = 0
    ReplayAgent.generated = 0
    ReplayAgent.builder = self
    @path = File.join(Dir.mktmpdir, "runs.jsonl")
    @keep = ENV.values_at("RUN", "REPLAY")
    @created = []
  end

  teardown do
    ENV["RUN"], ENV["REPLAY"] = @keep
    @created.each { |klass| Minitest::Runnable.runnables.delete(klass) }
  end

  def run_eval(script, message: "hi", runs: 3, pass_rate: 1.0, check: "ok")
    ReplayAgent.script = script
    path = @path
    klass = Class.new(ActiveAI::Eval) do
      agent ReplayAgent
      self.record_path = path
      define_method(:check) { check }
      eval("case", runs: runs, pass_rate: pass_rate) { assert_contains ask(message: message), check }
    end
    @created << klass
    klass.new("test_eval_case").run
  end

  def record! = (ENV["RUN"] = "1"; ENV["REPLAY"] = nil)
  def replay! = (ENV["RUN"] = nil; ENV["REPLAY"] = "1"; ReplayAgent.calls = 0; ReplayAgent.generated = 0)

  test "a recorded run keeps each ask: the request fingerprint, the Response and the raw reply" do
    record!
    run_eval([ "ok one", "ok two", "ok three" ])

    asks = JSON.parse(File.readlines(@path).last)["results"].map { |result| result["asks"].first }
    assert_equal %w[m1 m2 m3], asks.map { |ask| ask["raw"].first["id"] }
    assert_equal [ "ok one", "ok two", "ok three" ], asks.map { |ask| ask["response"]["text"] }
    assert_equal 1, asks.map { |ask| ask["request"] }.uniq.size
    assert_match(/\A\h{64}\z/, asks.first["request"])
  end

  test "replay scores the recorded answers with no agent built and no model call" do
    record!
    run_eval([ "ok", "ok", "ok" ])
    replay!

    result = run_eval([ "this is never used" ])

    assert_empty result.failures
    assert_equal 0, ReplayAgent.generated, "the agent is built to fingerprint the request, but never asked"
  end

  test "replay re-scores: a check that changed gives a different answer on the same recorded text" do
    record!
    run_eval([ "ok fine", "ok fine", "nope" ])
    replay!

    result = run_eval([ "unused" ], check: "fine")

    assert result.failures.any?
    assert_match "2/3 runs passed", result.failures.first.message
  end

  test "replay stops when the request changed since the recording, and says to record again" do
    record!
    run_eval([ "ok" ], message: "when do we ship?", runs: 1)
    replay!

    result = run_eval([ "unused" ], message: "a different question", runs: 1)

    assert_empty result.failures.grep(Minitest::Skip)
    assert_match "the request differs from the recorded one", result.failures.first.message
    assert_instance_of Minitest::UnexpectedError, result.failures.first
  end

  test "replay with nothing recorded skips and says where it looked" do
    replay!

    result = run_eval([ "ok" ], runs: 1)

    assert result.skipped?
    assert_match "nothing recorded to replay", result.failures.first.message
    assert_match @path, result.failures.first.message
  end

  test "the newest recording wins, and a replay appends nothing" do
    record!
    run_eval([ "ok" ], runs: 1)
    run_eval([ "nope" ], runs: 1, pass_rate: 0.0)
    replay!
    before = File.readlines(@path).size

    result = run_eval([ "unused" ], runs: 1)

    assert result.failures.any?, "the newest recording says nope"
    assert_equal before, File.readlines(@path).size
  end

  test "a replay is planned as zero calls and needs no key" do
    replay!
    klass = Class.new(ActiveAI::Eval) { agent ReplayAgent }
    klass.eval("x", runs: 4) { }
    @created << klass
    plan = ActiveAI::Eval::Plan.new([ klass ])

    assert_equal 0, plan.calls
    assert_empty plan.missing_keys
    assert_match "no model calls", plan.to_s
    assert_match "calls: 0", plan.to_s
  end

  test "Recording.fingerprint is nil for an agent with no build_params, and follows the request" do
    assert_nil ActiveAI::Eval::Recording.fingerprint(Object.new)
    one = ActiveAI::Eval::Recording.fingerprint(ReplayAgent.new(message: "a"))
    assert_equal one, ActiveAI::Eval::Recording.fingerprint(ReplayAgent.new(message: "a"))
    refute_equal one, ActiveAI::Eval::Recording.fingerprint(ReplayAgent.new(message: "b"))
  end

  test "a recording line that is not JSON is skipped, not fatal" do
    record!
    run_eval([ "ok" ], runs: 1)
    File.open(@path, "a") { |file| file.puts "{ broken" }

    found = ActiveAI::Eval::Recording.new(@path).find(eval: "anonymous: case")
    assert_equal "anonymous: case", found["eval"]
  end
end
