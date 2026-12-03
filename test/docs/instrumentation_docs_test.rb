require "test_helper"
require "support/fake_openai_agent"

# docs/instrumentation.md is what an app codes its subscribers against. These fail when the code and the doc drift apart:
# an event added without a section, a documented event that is never fired, or a payload key that is documented but not sent
# (or sent but not documented).
class InstrumentationDocsTest < ActiveSupport::TestCase
  DOC = File.read(File.expand_path("../../docs/instrumentation.md", __dir__))

  # Carried by every event and explained once, at the top of the doc, not in each event's table.
  EVERYWHERE = %w[run_id span_id parent_span_id caller_type caller_name request_id job_id].freeze

  # Keys the doc says are sent only sometimes ("when the agent declares one").
  SOMETIMES = { "agent_request.active_ai" => %w[options response_schema], "workflow_step.active_ai" => %w[usage] }.freeze

  # Events that need more than a fake provider to fire (a routing model, a skill with content, a database), so their keys are not checked here.
  NOT_FIRED_OFFLINE = %w[orchestrator_route.active_ai orchestrator_dispatch.active_ai skill_resolve.active_ai record_query.active_ai].freeze

  class EchoTool < ActiveAI::Tool::Base
    tool_name "echo"
    description "Echoes its input"
    param :text, type: :string, description: "Text"
    def call(text:) = "echo #{text}"
  end

  class BothStepsWorkflow < ActiveAI::Workflow::Base
    def run(input)
      step(EchoTool, text: input)
      parallel_step([ EchoTool, { text: input } ])
    end
  end

  class PingCommand < ActiveAI::Command::Base
    command_name "ping"
    description "Ping"
    trigger phrase: "/ping"
    response_type :json
    def call(argument: nil) = "pong #{argument}"
  end

  def documented_events = DOC.scan(/^### `([a-z_]+\.active_ai)`/).flatten
  def glance_events = DOC[/## Events at a glance.*?(?=\n## Event reference)/m].scan(/^\| \[`([a-z_]+)`\]/).flatten.map { |name| "#{name}.active_ai" }

  # Every "name.active_ai" in the library's code (comments do not count: a comment is not an event).
  def emitted_events
    Dir[File.expand_path("../../lib/**/*.rb", __dir__)].flat_map do |file|
      File.readlines(file).reject { |line| line.strip.start_with?("#") }.join.scan(/["']([a-z_]+\.active_ai)["']/).flatten
    end.uniq
  end

  # name => the payload keys it carried, over everything fired while the block ran.
  def fired
    seen = Hash.new { |hash, name| hash[name] = Set.new }
    subscriber = ActiveSupport::Notifications.subscribe(/\.active_ai\z/) { |name, _start, _finish, _id, payload| seen[name].merge(payload.keys.map(&:to_s)) }
    yield
    seen
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def documented_keys(event)
    section = DOC[/^### `#{Regexp.escape(event)}`.*?(?=\n### |\n## |\z)/m]
    section.scan(/^\| `:(\w+)` \|/).flatten.to_set
  end

  test "the doc has a section for every event the code fires, and for nothing else" do
    assert_equal emitted_events.sort, documented_events.sort
  end

  test "the at-a-glance table lists exactly the documented events, and each link lands on its section" do
    assert_equal documented_events.sort, glance_events.sort

    anchors = documented_events.map { |name| name.downcase.delete(".") }
    DOC[/## Events at a glance.*?(?=\n## Event reference)/m].scan(/\]\(#([a-z_]+)\)/).flatten.each do |anchor|
      assert_includes anchors, anchor, "the link #{anchor} does not match any event heading"
    end
  end

  test "the keys documented for the events an agent, a tool, a workflow and a command fire are the keys they send" do
    agent, = FakeOpenAIAgent.build(FakeOpenAIAgent.tool_then_answer)
    events = fired do
      agent.generate
      BothStepsWorkflow.run("x")
      PingCommand.new.call(argument: "x")
    end

    assert_equal (documented_events - NOT_FIRED_OFFLINE).sort, events.keys.sort, "an event this test could fire is missing from what it fired"

    events.each do |name, keys|
      documented = documented_keys(name)
      assert_empty keys - documented - EVERYWHERE, "#{name} sends keys the doc does not list"
      assert_empty documented - keys - SOMETIMES.fetch(name, []), "#{name} documents keys it does not send"
    end
  end
end
