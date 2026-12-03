# Testing

ActiveAI ships a `TestHelper` module and a set of testing conventions to keep agent tests fast and deterministic — no real API calls in the test suite.

---

## Setup

Include the test helper in your test base class:

```ruby
# test/test_helper.rb
require "active_ai/test_helper"

class ActiveSupport::TestCase
  include ActiveAI::TestHelper
end
```

---

## Helpers at a glance

Everything below comes from `ActiveAI::TestHelper`.

| Helper | What it's for | Details |
|---|---|---|
| `stub_ai_response(agent, response:)` | Replace an agent's stream with a fixed string. | [Stub helpers](#stub-helpers) |
| `stub_provider(agent, response:, tool_calls:)` | Simulate the agentic loop, tool calls included. | [Stub helpers](#stub-helpers) |
| `stub_memory_recall(memories:)` / `restore_memory_recall` | Control which memories are injected. | [Stub helpers](#stub-helpers) |
| `build_ai_response(**overrides)` | **New.** Build an `ActiveAI::Response` without calling a provider. | [Response assertions](#response-assertions) |
| `assert_ai_complete(response)` | **New.** The model finished: not cut off, refused, or stopped for a tool. | [Response assertions](#response-assertions) |
| `assert_ai_finish_reason(response, :truncated)` | **New.** The model stopped for this reason. | [Response assertions](#response-assertions) |
| `assert_ai_structured(response)` | **New.** There is a parsed `response.data` (says why if not). | [Response assertions](#response-assertions) |
| `assert_ai_within(response, output_tokens:, total_tokens:, seconds:)` | **New.** The call stayed inside a budget. | [Response assertions](#response-assertions) |
| `assert_ai_served_by(response, provider:, model:)` | **New.** Who answered, and which model served it. | [Response assertions](#response-assertions) |
| `assert_ai_tool_called` / `refute_ai_tool_called` / `assert_no_ai_tools_called` | Which tools ran. | [Tool call assertions](#tool-call-assertions) |
| `assert_agent_system_includes` / `refute_agent_system_includes` | What is in the system prompt. | [System prompt assertions](#system-prompt-assertions) |

---

## Stub helpers

### `stub_ai_response` — bypass the provider entirely

Replaces an agent's `stream` method for a single test, yielding a fixed response string. Use when you only care about what happens *after* the agent responds, not about the provider interaction:

```ruby
test "saves the assistant message after stream" do
  agent = WritingAgent.new(document: @document, message: "Summarize this.")
  stub_ai_response(agent, response: "Here is your summary.")

  agent.stream do |event|
    # receives "Here is your summary." as a single chunk
  end

  assert_equal "Here is your summary.", agent.complete
end
```

The stub calls the block exactly once with the full response string, then returns. `last_usage` returns nil. `last_tool_call_results` returns `[]`.

### `stub_provider` — simulate the agentic loop

Stubs the provider instance directly, letting you test the full agentic loop (tool dispatch, result accumulation) without a real API call. Use this when you need to verify tool execution:

```ruby
# Simple — provider returns a text response
stub_provider(agent, response: "Here is your answer.")

# With a tool call — provider first requests a tool, then responds
stub_provider(agent,
  response:   "Research complete.",
  tool_calls: [{ id: "t1", name: "web_search", input: { "query" => "Rails 8" } }])

agent.stream { }
assert_ai_tool_called agent, :web_search
assert_equal "Research complete.", agent.complete
```

`tool_calls` triggers a two-turn loop: turn 1 the provider requests the tool, turn 2 it produces the final response. Only affects the stubbed instance.

### `stub_memory_recall` — control what memories are injected

Stubs `ActiveAI::Memory.recall` to return a fixed set of memories, bypassing the database:

```ruby
# With a block — automatically restored when block exits
stub_memory_recall(memories: [memory]) do
  assert_agent_system_includes agent, "Be concise"
end

# Without a block — restore manually in teardown
stub_memory_recall(memories: [memory])
assert_agent_system_includes agent, "Be concise"
restore_memory_recall
```

Pass `memories: []` (the default) to assert that no memory is injected.

---

## Response assertions

For an `ActiveAI::Response` (what `agent.generate` returns; see [response.md](response.md)). Each failure says what the
model actually did (why it stopped, who answered, a peek at the text), so a red test explains itself.

```ruby
response = agent.generate

assert_ai_complete response                          # finished: not cut off, refused, or stopped for a tool
assert_ai_finish_reason response, :truncated         # test how your app handles a cut-off or refused answer
assert_ai_structured response                        # response.data is present (says why if not)
assert_ai_within response, output_tokens: 400, seconds: 10
assert_ai_served_by response, provider: :openai, model: /\Agpt-5/
```

`build_ai_response` makes a Response without calling a provider, for testing code that consumes one. It defaults to a
complete answer; override anything:

```ruby
response = build_ai_response(finish_reason: :truncated, text: "1, 2, 3")
response = build_ai_response(data: { "title" => "Hi" }, text: '{"title":"Hi"}')
```

---

## Tool call assertions

### `assert_ai_tool_called`

Asserts a specific tool was invoked in the last `stream` call:

```ruby
test "invokes web_search when asked about current events" do
  agent = ResearchAgent.new(message: "What happened today in tech?")
  stub_provider(agent, response: "done", tool_calls: [{ id: "t1", name: "web_search", input: { "query" => "tech news" } }])
  agent.stream { }

  assert_ai_tool_called agent, :web_search
end
```

### `refute_ai_tool_called`

Asserts a specific tool was NOT invoked:

```ruby
agent.stream { }
refute_ai_tool_called agent, :web_search
```

### `assert_no_ai_tools_called`

Asserts no tools were invoked at all — useful for verifying clean, tool-free runs:

```ruby
agent.stream { }
assert_no_ai_tools_called agent
```

All three check `agent.last_tool_call_results` and do not assert what any tool returned.

---

## System prompt assertions

`assert_agent_system_includes` and `refute_agent_system_includes` call `to_canonical_params[:system]` and assert on the result — no provider call needed:

```ruby
test "memory block is prepended when memories exist" do
  stub_memory_recall(memories: [warm_memory]) do
    agent = WritingAgent.new(document: @document, message: "Write.")
    assert_agent_system_includes agent, "Historical context"
    assert_agent_system_includes agent, "Use short paragraphs"
  end
end

test "no memory block when recall is empty" do
  stub_memory_recall(memories: []) do
    agent = WritingAgent.new(document: @document, message: "Write.", system: "Be helpful.")
    refute_agent_system_includes agent, "Historical context"
  end
end
```

## Inspecting canonical params directly

For assertions not covered by the named helpers, read `to_canonical_params` directly:

```ruby
test "includes document context in messages" do
  agent = WritingAgent.new(document: @document, message: "Write a summary.")
  params = agent.to_canonical_params

  assert_includes params[:messages].map { |m| m[:content] }, @document.body
end

test "memory block is prepended to system prompt" do
  memory = ActiveAIMemory.create!(agent_class: "WritingAgent", ...)
  params = WritingAgent.new(document: @document, message: "Write.").to_canonical_params

  assert_includes params[:system], "Historical context"
ensure
  memory.destroy
end
```

`to_canonical_params` is safe to call in tests — it exercises the full build chain (memory recall, skill formatting, prompt file loading) without touching the network.

---

## Testing tools

Test tool `call` methods directly — no agent needed:

```ruby
class PriceCheckToolTest < ActiveSupport::TestCase
  setup do
    @tool = PriceCheckTool.new
  end

  test "returns the price for a known SKU" do
    product = products(:widget)
    assert_equal "$9.99", @tool.call(sku: product.sku)
  end

  test "returns not found for unknown SKU" do
    assert_equal "Product not found.", @tool.call(sku: "MISSING")
  end
end
```

---

## Testing skills

Test skill content in isolation:

```ruby
class ToneSkillTest < ActiveSupport::TestCase
  test "formal context produces formal tone instruction" do
    content = ToneSkill.content(context: "formal contract review")
    assert_includes content, "formal"
  end

  test "default context produces conversational tone" do
    content = ToneSkill.content
    assert_includes content, "conversational"
  end
end
```

---

## Fixtures for memory tests

The generator creates starter fixtures in `test/fixtures/active_ai_memories.yml`:

```yaml
writing_intro:
  subject_type: "Document"
  subject_id: 1
  agent_class: "WritingAgent"
  scope: "introduction"
  tier: "warm"
  summary:
    decisions:
      - description: "Use first-person voice"
        confidence: 0.9
    open_threads: []
    identity_updates: []
    resolved: []
    agent_observations: []
  token_estimate: 50
  access_count: 3
  last_accessed_at: "2026-01-15 10:00:00"
```

For tests that create memory records directly (to test specific recall behavior), create and destroy them in the test body rather than relying on fixtures — memory tests are often sensitive to the exact set of records present.

```ruby
test "warm memories for this document appear in system prompt" do
  memory = ActiveAIMemory.create!(
    agent_class:  "WritingAgent",
    subject_type: @document.class.name,
    subject_id:   @document.id,
    tier:         "warm",
    summary: { "decisions" => [{ "description" => "Use bullets", "confidence" => 0.9 }],
               "open_threads" => [], "identity_updates" => [], "resolved" => [], "agent_observations" => [] },
    last_accessed_at: 1.hour.ago
  )

  system_prompt = WritingAgent.new(document: @document, message: "Write.").to_canonical_params[:system]
  assert_includes system_prompt, "Use bullets"
ensure
  memory&.destroy
end
```

---

## Test configuration

By default, `config/ai.yml` sets a cheaper model in the test environment:

```yaml
test:
  <<: *default
  model: claude-haiku-4-5-20251001
```

Since `stub_ai_response` bypasses the provider entirely, the model name in the test environment only matters for tests that intentionally make real API calls (integration tests, acceptance tests). Keep those in a separate file or tag them so they can be skipped in CI.

---

## Running this gem's own tests

```bash
bundle exec rake test        # offline: no network, no keys; leaves the repo untouched
bundle exec rake test:live   # contract tests against the real APIs (opt-in)
```

`test:live` runs one contract against OpenAI and Anthropic: model discovery, a completion, streaming, structured
output, `provider_options`, and the error shapes (unknown model, malformed request, bad key; blocking and streaming).
It needs `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`, costs a few cents, and skips a provider whose key or model is missing.
Models default to a cheap one and a flagship per provider; override with `ACTIVE_AI_LIVE_OPENAI_MODELS` / `ACTIVE_AI_LIVE_ANTHROPIC_MODELS` (comma-separated). Both, because a cheap model alone once hid a bug: Anthropic's forced tool choice worked on Haiku and is rejected by Sonnet 5.5, Opus 5.5 and Fable 5.1.

Why it exists: stubbed SDK clients only confirm what we already believe. Two bugs passed hundreds of green offline
tests, because OpenAI had stopped accepting `max_tokens` and, while streaming, the SDK returns an error body cut off
mid-object. Both only appear on the real wire.

`ACTIVE_AI_RECORD=1 bundle exec rake test:live` also rewrites `test/fixtures/provider_errors/*.json` from the real
error responses. The offline suite replays them (`recorded_errors_test.rb`), so what a provider really sends keeps
being tested without network access. Re-record when a provider changes its error format, and look at the files
before committing them.

---

## Evals against a real model

The tests above never call a model. To check how a prompt does on a real one, several times over, write an eval: see the [evals guide](evals.md). `bin/rails ai:test` runs the free tests in `test/ai/`; `bin/rails ai:eval` plans and runs the evals.

---

## Comparing providers in your own app

`rails generate active_ai:evaluation` scaffolds a harness (`bin/rails ai:compare`) that runs your own scenarios through
each provider and scores them with checks, with a blind transcript for the judgement a check cannot make. See the
[evaluation guide](evaluation.md). Its generated test uses `build_ai_response` above, so it needs no keys.
