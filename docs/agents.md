# Agents

An agent is a class that wraps one LLM conversation context. It declares its provider, model, tools, skills, and caching strategy at the class level. Instances hold the per-call state (history, context, message) and run the conversation.

Think of it like a database connection: the connection pool configuration lives on the class, and each instance is a single connection used for one conversation turn.

| Library handles | You implement |
|---|---|
| Agentic loop — stream → tool dispatch → continue until final response | Agent class inheriting `ApplicationAgent` |
| Provider routing, streaming, token counting, instrumentation | Class-level DSL: `provider`, `model`, `tools`, `skills`, etc. |
| `complete` accumulation, `run` class method, callbacks | `initialize` when you need to inject domain objects |
| Tool execution and error recovery | `instance_tools` when tools need per-call context |

---

## Generating an agent

```bash
rails generate active_ai:agent Writing
# creates app/ai/agents/writing_agent.rb, its unit test (test/ai/agents) and an eval (test/evals; --no-eval skips it)
```

Generated agents inherit from `ApplicationAgent`, which is your app-level base class (itself inheriting from `ActiveAI::Agent::Base`).

---

## Class-level DSL

All declarations on the class are inherited by subclasses and can be overridden at any level.

### `provider`

Sets the LLM provider for this agent:

```ruby
provider :anthropic   # or :openai, :xai, or any registered custom provider
```

### `model`

Sets the model name and optional max output tokens:

```ruby
model "claude-sonnet-4-6", max_tokens: 8096
```

`max_tokens` defaults to `ActiveAI.config.max_tokens` if not declared.

The model can also be a callable — useful when the model should be resolved at call time (e.g., from a database record):

```ruby
model -> { Setting.instance.anthropic_model || "claude-sonnet-4-6" }
```

### `system_prompt`

Sets a static system message directly on the class:

```ruby
system_prompt "You are a writing assistant. Be concise and direct."
```

For longer prompts, use a prompt file instead — see [prompt-files.md](prompt-files.md).

### `cache`

Declares which parts of the prompt should use provider-level caching (Anthropic prompt caching). Caching reduces latency and cost for content that doesn't change between calls.

```ruby
cache :system,       ttl: "1h"   # system prompt changes rarely
cache :source_files, ttl: "1h"   # source content changes rarely
cache :context,      ttl: "5m"   # document body changes more often
```

Valid block names: `:system`, `:source_files`, `:context`. TTL is advisory metadata passed to the provider — Anthropic respects it for cache invalidation hints.

### `tools`

Registers a tool (class or instance) the model can invoke. Accepts a single class or an array:

```ruby
tools ActiveAI::Tools::WebSearch
tools ActiveAI::Tools::WebPageReader
tools MyCustomTool
tools [WebSearchTool, WebPageReaderTool]
```

Class-registered tools are shared across all instances. For tools that need per-call context (like a document reference), use `instance_tools` instead.

### `skills`

Registers behavioral instructions that shape how the model responds. Skills are prepended to the system prompt as separate instruction blocks:

```ruby
skills ToneSkill
skills [BlogStructureSkill, CitationStyleSkill]
skills ToneSkill, VoiceSkill                              # several at once
skills FormalToneSkill, if: -> { @context.present? }      # conditional: also unless:, or a trailing block
skills "Always prefer active voice over passive voice."   # inline string
```

See [skills.md](skills.md) for details.

### `description`

Provides a human-readable description of what the agent does. Required when registering with an Orchestrator. Setting it also auto-registers the class in `ActiveAI.registry`:

```ruby
description "Drafts, edits, and structures written content inside a document."
```

### `max_tokens`

How many tokens the model may write back: a positive Integer, or `:unlimited`. It is independent of the model, so
switching providers stays a config change.

```ruby
class ChatAgent < ApplicationAgent
  max_tokens 700          # a short chat reply
end

class ReportAgent < ApplicationAgent
  max_tokens :unlimited   # no limit below what the model can do
end
```

| Provider | Parameter | `:unlimited` |
|---|---|---|
| OpenAI | `max_output_tokens` | Omitted: the model writes up to its own maximum. |
| xAI | `max_tokens` | Omitted. |
| Anthropic | `max_tokens` (required) | The model's own maximum output, read from Anthropic's models API (128000 for the Claude 5 family) and remembered per model; a conservative 32000 is used if the lookup fails. |

Precedence: the agent's `max_tokens`, then `model "name", max_tokens: n` (still works), then `max_tokens` in `config/ai.yml`
(which also accepts `unlimited`). `agent.resolved_max_tokens` returns what will be used. Anything else raises
`ArgumentError` where it is declared.

On a reasoning model the limit also pays for hidden thinking, so a tight cap can truncate an answer or leave it empty.
That comes back as a `Response` with `finish_reason: :truncated`, not an error. See [response.md](response.md). Anthropic
treats very large limits as requiring streaming; agents stream, so this only matters if you call a provider's `call` directly.

### `response_schema`

Constrains the answer to JSON matching a JSON Schema, using each provider's own mechanism, and read it with
`complete_structured`, which returns a Hash:

```ruby
class SummaryAgent < ApplicationAgent
  response_schema name: "summary", schema: {
    type: "object",
    properties: { title: { type: "string" }, points: { type: "array", items: { type: "string" } } },
    required: %w[title points],
    additionalProperties: false
  }
end

SummaryAgent.new(message: "Summarize this.").complete_structured
# => { "title" => "...", "points" => ["...", "..."] }
```

| Provider | Mechanism | Notes |
|---|---|---|
| OpenAI | `text.format: json_schema` (`/v1/responses`) | `strict: true` by default, which requires `additionalProperties: false` and every property in `required`; pass `strict: false` to relax. A refusal comes back as a `Response` with `finish_reason: :refused`. |
| Anthropic | `output_config.format` (native structured outputs) | Works on every Claude model tried (Haiku, Sonnet, Opus, Fable, 4.x and 5.x). `name`, `description` and `strict` are ignored. Still validate what comes back. Not tried together with `tools`. |
| xAI | `response_format: json_schema` (chat completions) | Not covered by the live contract tests. |

`complete_structured` raises `ActiveAI::StructuredOutputError` (with `#raw`) if the text is not a JSON object, saying so when
the answer was cut off at the token limit, and
`ConfigurationError` if the agent declares no schema. `complete` still returns the JSON text.

### `effort`

How hard the model should think, the same on every provider: `effort :low`, `:medium` or `:high` (anything else raises `ArgumentError`).
OpenAI gets `reasoning.effort`, Anthropic `output_config.effort` on the Claude models that take it, and xAI ignores it. Unset, each
provider keeps its own default. `provider_options` wins over it. Override `resolved_effort` for a per-instance value. See
[providers.md](providers.md#effort) for the mapping and the models that refuse the field.

### `provider_options`

Passes extra request parameters to one provider untouched, for anything a provider adds that the gem has not caught
up with. A `nil` value removes a parameter the gem would otherwise send. Override `request_options` for per-instance values.

```ruby
class ThoughtfulAgent < ApplicationAgent
  provider_options openai: { reasoning_effort: "low" }, anthropic: { temperature: 0.2 }
end
```

### `before_complete` / `after_complete`

Lifecycle hooks that fire around the `complete` call (not around `stream` directly — `complete` wraps `stream`). Useful for logging, metrics, validation, or broadcasting:

```ruby
class WritingAgent < ApplicationAgent
  before_complete :validate_inputs
  after_complete  :broadcast_result

  private

  def validate_inputs
    raise ArgumentError, "message is required" if @message.blank?
  end

  def broadcast_result
    # called after the full agentic loop completes
  end
end
```

Accepts method names (symbols), blocks, or procs — the same interface as any `ActiveSupport::Callbacks` hook. Multiple callbacks can be declared; they fire in declaration order for `before_complete` and reverse order for `after_complete`.

These hooks do **not** fire when calling `stream` directly — only through `complete`. If you need to instrument the stream path, subscribe to the `stream.active_ai` notification instead (see [streaming.md](streaming.md)).

### `recall_memory`

Opts the agent into the memory system. Retrieved memories are prepended to the system prompt as soft-signal context:

```ruby
recall_memory strategy: :warm, token_budget: 600
```

See [memory.md](memory.md) for details.

---

## Instance interface

### `initialize`

`ApplicationAgent#initialize` accepts these keyword arguments:

| Argument | Type | Description |
|---|---|---|
| `message:` | string | The user's current message |
| `system:` | string | Overrides the class-level `system_prompt` for this call |
| `context:` | string | Prepended as a read user/assistant exchange (for passing large content) |
| `source_files:` | array | Array of file-like objects with caching support |
| `history:` | array | Prior message objects (must respond to `.role`, `.content`) |
| `skills:` | array | Per-call skills merged with class-level skills: a Skill class, a string, a `{ content: }` hash, or any object with `id`, `name`, `content` |
| `focus:` | string | Selected text to prepend to the message |
| `file_name:` | string | Attached file name to prepend to the message |
| `file_content:` | string | Attached file content to prepend to the message |
| `provider:` | string/symbol | Runtime provider override |
| `model:` | string | Runtime model override |

Subclasses can declare their own `initialize` to accept domain objects, then call `super`:

```ruby
class WritingAgent < ApplicationAgent
  def initialize(document:, **kwargs)
    @document = document
    super(**kwargs)
  end
end
```

### `stream(&block)`

Runs the full agentic loop. Yields events as they arrive:

```ruby
agent.stream do |event|
  case event
  when String
    # text chunk — write to client
  when Hash
    # tool call: { tool_call: { id:, name:, input: } }
  end
end
```

The loop: calls the provider → if tool calls come back, executes them and sends results back → continues until the provider produces a final text response with no more tool calls.

Raises `ActiveAI::ToolLoopError` if the loop exceeds `ActiveAI::Agent::Base::MAX_TOOL_ITERATIONS` (default: 20) without producing a final text response. This prevents runaway loops when a model keeps requesting tools indefinitely. Override the constant on your agent class if a legitimate use case needs more turns:

```ruby
class ResearchAgent < ApplicationAgent
  MAX_TOOL_ITERATIONS = 40
end
```

### `complete`

Blocking version of `stream`. Runs the agentic loop and returns the full accumulated response string:

```ruby
response = agent.complete
```

### `to_canonical_params`

Returns the params hash that would be sent to the provider. Useful for inspecting what an agent will send without making an actual API call:

```ruby
params = agent.to_canonical_params
params[:system]    # => "You are a writing assistant..."
params[:messages]  # => [{ role: "user", content: "..." }]
params[:tools]     # => [{ name: "web_search", ... }]
```

### `last_usage`

Returns token usage from the most recent call:

```ruby
agent.last_usage
# => {
#      input_tokens: 412,
#      output_tokens: 89,
#      cache_creation_tokens: 312,
#      cache_read_tokens: 100,
#      stop_reason: "end_turn",
#      provider_request_id: "req_01Abc..."
#    }
```

### `last_tool_call_results`

Returns the tool results from the most recent `stream` call:

```ruby
agent.last_tool_call_results
# => [{ id: "tc_1", name: "web_search", result: "..." }]
```

---

## Instance tools

For tools that need per-call context (like a reference to the current document), override `instance_tools`:

```ruby
class WritingAgent < ApplicationAgent
  def initialize(document:, **kwargs)
    @document = document
    super(**kwargs)
  end

  def instance_tools
    return [] unless @document
    [
      WriteDocumentSectionTool.new(document: @document),
      InsertDocumentSectionTool.new(document: @document)
    ]
  end
end
```

`all_tools` merges class-level tools and instance tools automatically. The provider sees all of them in the `tools` array.

---

## Convenience class method

`ActiveAI::Agent::Base` defines `run` for single-call invocations, used primarily by the Orchestrator:

```ruby
WritingAgent.run("Summarize this document.", document: @doc)
# => "Here is a summary..."
```

Internally this calls `new(message:, **context).complete`.

---

## Required override: `build_messages`

`ActiveAI::Agent::Base` defines `build_messages` as `raise NotImplementedError`. Your `ApplicationAgent` must implement it. It receives no arguments and must return an array of `{ role:, content: }` hashes:

```ruby
private

def build_messages
  messages = []

  if @context.present?
    messages << { role: "user",      content: @context.to_s }
    messages << { role: "assistant", content: "Understood. I have read the full document. What would you like to discuss?" }
  end

  @history.each do |msg|
    content = msg.content.to_s
    next if content.blank?
    messages << { role: msg.role.to_s, content: content }
  end

  messages << { role: "user", content: @message } if @message.present?
  messages
end
```

`build_messages` is where you translate your app's `Message` records into the wire format the provider expects. The gem cannot implement this because it has no knowledge of your `Message` model's schema (`msg.role`, `msg.content`, attached file fields, etc.).

`validate_history!` runs automatically before `build_messages` is called — you do not need to validate role alternation yourself.

---

## Optional override: `build_system_prompt`

`ActiveAI::Agent::Base` builds the system prompt via `build_system_prompt`. The default implementation returns `(@system.presence || self.class._system_prompt).to_s` — preferring the instance-level `system:` kwarg if passed, falling back to the class-level `system_prompt` DSL.

Override this in `ApplicationAgent` to inject app-level context into the system prompt for all agents. The canonical example is memory recall — prepend a recalled memory block before the agent's own system prompt:

```ruby
private

def build_system_prompt
  base   = super  # instance system: kwarg or class-level system_prompt DSL
  memory = recalled_memory_block  # returns "" if no memory config or recall fails
  [memory, base].select(&:present?).join("\n\n")
end
```

`recalled_memory_block` is a method you implement in `ApplicationAgent` using `ActiveAI::Memory::Formatter` — it is not provided by the gem. See [memory.md](memory.md) for the full wiring.

Individual agents can override `build_system_prompt` further. The hook is designed for layered composition — each level calls `super` and adds its own block above it.
