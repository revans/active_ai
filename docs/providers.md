# Providers

A provider wraps one LLM API. Providers handle request formatting, streaming, tool call extraction, and usage reporting. The agent declares which provider to use; the provider does the wire-level work.

**For built-in providers (Anthropic, OpenAI, xAI):** you declare `provider :anthropic` on the agent. That's it — the library handles everything else.

**For custom providers:** you implement the `Provider::Base` interface (see below) and call `ActiveAI.register_provider`. The library handles routing, key resolution, and the agentic loop.

---

## Built-in providers

### Anthropic

```ruby
provider :anthropic
model "claude-sonnet-4-6", max_tokens: 8096
```

Requires `gem "anthropic"` in your Gemfile.

API key resolution order: `api_key_resolver` → `Rails.application.credentials.active_ai.anthropic_api_key` → `ENV["ANTHROPIC_API_KEY"]`

**Available models:** `claude-sonnet-4-6`, `claude-haiku-4-5-20251001`, `claude-opus-4-8` (plus any new models returned by the `/v1/models` endpoint).

**Prompt caching:** Anthropic supports cache control on system blocks, giving latency and cost reductions for content that doesn't change between calls. ActiveAI applies caching automatically based on your `cache` declarations:

```ruby
cache :system,       ttl: "1h"   # base system prompt cached for 1 hour
cache :source_files, ttl: "1h"   # source file content cached for 1 hour
cache :context,      ttl: "5m"   # document context cached for 5 minutes
```

Each skill also gets its own cache block, so individual skills can be cached independently.

**Usage fields returned:** `input_tokens`, `output_tokens`, `cache_creation_tokens`, `cache_read_tokens`, `stop_reason`, `provider_request_id`.

---

### OpenAI

```ruby
provider :openai
model "gpt-5.5"
```

Requires `gem "ruby-openai"` in your Gemfile.

API key resolution: `api_key_resolver` → `Rails.application.credentials.active_ai.openai_api_key` → `ENV["OPENAI_API_KEY"]`

**Wire:** OpenAI is spoken over `/v1/responses` only. OpenAI's newest models (the GPT-6 Astra line and the 5.6 Sol, Luna and Terra models) refuse function tools on `/v1/chat/completions`, so there is no chat fallback and no routing by model name. A model that cannot be used on `/v1/responses` (audio, image, live, realtime, transcribe, moderation, embedding, search and similar) is left out of `OpenAI.models`.

**Available models:** `gpt-5.5`, `gpt-5.4`, `gpt-5.4-mini`, `gpt-5.4-nano` (plus live models from the API). Older chat-only ids work only if they also work on `/v1/responses`.

**Output limit:** the agent's `max_tokens` is sent as `max_output_tokens`, which also counts reasoning tokens. `:unlimited` sends no limit parameter at all. See [`max_tokens`](agents.md#max_tokens).

**Reasoning effort:** one setting works on every provider, `effort :low | :medium | :high` on the agent (see "Effort" below). OpenAI turns it into `reasoning.effort`. The rest of this paragraph is the OpenAI-specific control, which wins over `effort`. A model that reasons (names starting `o1`..`o9`, `gpt-5`, `gpt-6`) is sent `reasoning: { effort: "low" }` unless the caller chooses. Set it from outside the gem, per agent or per call:

```ruby
provider_options openai: { reasoning_effort: "high" }   # or reasoning: { effort: "high" }
provider_options openai: { reasoning_effort: nil }      # send no effort at all
ActiveAI::Provider::OpenAI.default_reasoning_effort = "medium"   # the app-wide default; nil turns it off
```

Not every model takes every value (GPT-6 Astra takes `low` to `max`, not `none`). A model name that does not look like a reasoning model gets no effort unless you pass one.

**Storage:** every request sends `store: false`, so OpenAI keeps nothing. Pass `provider_options openai: { store: true }` to change that. Reasoning items a model returns with a tool call are sent back with the tool result inside the same answer (with `store: false` they arrive encrypted), and are not carried into later answers.

**Caching:** the system prompt, skills and source files go in `instructions`. OpenAI's own automatic prompt caching applies to repeated prefixes.

**Tools:** sent flat (`{ type: "function", name:, description:, parameters:, strict: false }`). `strict` is off so tools with optional parameters keep working.

**Errors:** when OpenAI rejects a streamed request, the SDK hands over only the first piece of the error body. The provider then repeats the request once, non-streamed and capped at 16 output tokens, to get OpenAI's own full explanation into `ProviderError#provider_message`.

**Usage fields returned:** `input_tokens`, `output_tokens`, `cache_creation_tokens`, `cache_read_tokens`, `reasoning_tokens`, `stop_reason`, `provider_request_id`.

---

### xAI (Grok)

```ruby
provider :xai
model "grok-3"
```

Requires `gem "ruby-openai"` in your Gemfile. xAI stays on `/v1/chat/completions`: it inherits from `Provider::ChatCompletions` (the chat wire OpenAI used to share) and overrides only the API base URL and model list.

API key resolution: `api_key_resolver` → `Rails.application.credentials.active_ai.xai_api_key` → `ENV["XAI_API_KEY"]`

**Available models:** `grok-3`, `grok-3-mini`.

---

## Provider model defaults

`ApplicationAgent` ships with defaults so agents that declare a provider but no model get the right fallback automatically:

```ruby
self.provider_model_defaults = {
  anthropic: "claude-sonnet-4-6",
  openai:    "gpt-5.5",
  xai:       "grok-3"
}
```

Override `provider_model_defaults` on your `ApplicationAgent` to change these.

---

## Model list caching

Each provider caches its live model list for 24 hours (using `ActiveSupport::Cache`). If the API call fails, it falls back to a hardcoded `model_defaults` array. You can call `ProviderClass.models` to get the current list:

```ruby
ActiveAI::Provider::Anthropic.models   # => ["claude-sonnet-4-6", "claude-haiku-4-5-20251001", ...]
ActiveAI::Provider::OpenAI.models      # => ["gpt-5.5", "gpt-5.4", ...]
```

---

## Custom providers

Create a class that inherits from `ActiveAI::Provider::Base`:

```ruby
class GeminiProvider < ActiveAI::Provider::Base
  MODEL_DEFAULTS = %w[gemini-2.0-flash gemini-1.5-pro].freeze

  def self.model_defaults
    MODEL_DEFAULTS
  end

  def self.fetch_models(api_key:)
    # Hit the provider's models endpoint and return an array of model ID strings.
    # Return nil on failure — ActiveAI falls back to model_defaults.
    response = Net::HTTP.get_response(URI("https://generativelanguage.googleapis.com/v1beta/models"),
                                      { "Authorization" => "Bearer #{api_key}" })
    JSON.parse(response.body)["models"].map { |m| m["name"] }
  rescue
    nil
  end

  def stream(params, &block)
    # params contains: model, max_tokens, system, messages, tools, cacheable, skills, source_files
    # Yield each text chunk as a String.
    # After streaming completes, populate @last_tool_calls and @last_usage.
    # See lib/active_ai/provider/anthropic.rb for a full reference implementation.
  end
end
```

Register it in an initializer:

```ruby
ActiveAI.register_provider("gemini", "GeminiProvider")
```

After registration, `provider :gemini` works in any agent class.

### Provider interface (`ActiveAI::Provider::Base`)

| Method | Required? | Description |
|---|---|---|
| `stream(params, &block)` | Yes | Stream a response; yield text chunks as Strings |
| `model_defaults` | Yes (class) | Array of model ID strings (fallback when API unreachable) |
| `fetch_models(api_key:)` | No (class) | Hit provider's `/models` endpoint; return array or nil |
| `call(params)` | No | Blocking call; base implementation raises NotImplementedError |
| `last_tool_calls` | No | Tool calls extracted from the last response; base returns `[]` |
| `last_usage` | No | Token usage hash from the last call; base returns `nil` |
| `last_assistant_content` | No | Raw assistant content array from the last turn; base returns `[]` |
| `last_raw` | No | What the provider sent back for the last call, untouched (a Hash, or an Array of chunks), when `ActiveAI.capture_raw?` is true; else `nil`. Only that reply, never the request. See [`Response#raw`](response.md#raw). |
| `format_assistant_turn(content, tool_calls)` | No | Formats the assistant message to append to history before the tool result. **Must override if your provider uses a different wire format for tool calls.** Default is Anthropic format (content array). OpenAI requires `{ role: "assistant", content: nil, tool_calls: [...] }`. |
| `format_tool_result_messages(tool_results)` | No | Formats tool results as messages to append to history. **Must override if your provider expects a different structure.** Default bundles all results in one `role: "user"` message (Anthropic). OpenAI requires one `role: "tool"` message per result. |

`format_assistant_turn` and `format_tool_result_messages` are only called during the agentic loop (when the model returns tool calls). If your custom provider doesn't support tools, you can skip them. If it does, wrong formats here cause silent 400 errors from the provider API — override both to match your provider's wire format.

---

## Provider errors

Every failure from a provider SDK is raised as `ActiveAI::ProviderError`, and it says what the provider said:

```ruby
rescue ActiveAI::ProviderError => error
  error.message             # => "OpenAI: HTTP 400: Unsupported parameter: 'max_tokens' is not supported with this model. ..."
  error.status              # => 400    (nil when no HTTP response came back: timeout, refused connection)
  error.provider_message    # => "Unsupported parameter: ..."   the provider's own text, cleaned
  error.type                # => "invalid_request_error"        when the provider sent them
  error.code                # => "unsupported_parameter"
  error.param               # => "max_tokens"
  error.phase               # => :responded   (:not_sent | :sent_no_response | :responded)
  error.retry_after         # => 7            seconds, nil when the provider gave none
  error.provider_request_id # => "req_011..."
  error.usage               # => nil          tokens the provider reported before it failed
  error.retryable?          # => false
  error.cause               # the original SDK exception (nil when withheld: redaction on, or a key given for the call)
end
```

- A failure with no HTTP response is labelled `Network error:`; `error.network?` is true.
- While streaming, the SDK delivers an error body in pieces and the exception keeps only the first part, so the JSON
  can be cut off mid-object. Fields that arrived whole are still read; one cut off mid-value is not half-reported.
- If the body has no usable explanation, the SDK's own message is used. The message is never reduced to a bare status.
- What is read: the status, the error body, and the `Retry-After`, `retry-after-ms`, `request-id` and `x-request-id` headers.
  Request headers and the request body (your key and your prompt) are never read. Anything shaped like an API key in the provider's
  text, and any key you gave for the call, is replaced with `[redacted]`; control characters are flattened and the message is
  capped at `Provider::Base::MAX_PROVIDER_MESSAGE` characters.
- `Concerns::Streamable` sends `provider_message` to the browser when there is one.

### How each failure is classified

`phase` says whether the provider may have billed the request. See [call-options.md](call-options.md#what-a-failure-tells-you) for what
each phase means and how `retryable?` follows from it. Where the exceptions come from, by provider:

| What happened | Anthropic SDK | OpenAI / xAI (`ruby-openai`, Faraday) | `phase` |
|---|---|---|---|
| Connection refused, DNS failure, unreachable host or network, connect timeout | `APIConnectionError` caused by `ECONNREFUSED`, `SocketError`, `Net::OpenTimeout`... | `Faraday::ConnectionFailed` (original in `wrapped_exception`) | `:not_sent` |
| TLS handshake failure | `APIConnectionError` caused by `OpenSSL::SSL::SSLError` ("SSL_connect...") | `Faraday::SSLError` | `:not_sent` |
| Read or write timeout | `APITimeoutError` caused by `Net::ReadTimeout` | `Faraday::TimeoutError` | `:sent_no_response` |
| Connection reset, broken pipe, EOF | `APIConnectionError` caused by `ECONNRESET`, `EPIPE`, `EOFError` | `Faraday::ConnectionFailed` | `:sent_no_response` |
| Stream cut after it began, or ended without finishing | `ProviderError` raised by the provider | same | `:sent_no_response` |
| Error status (4xx, 5xx) | a subclass of `APIStatusError` | `Faraday::ClientError`, `Faraday::ServerError` | `:responded` |
| Anything not recognised | any other exception | any other exception | `:sent_no_response` |

The cause chain, including Faraday's `wrapped_exception`, is walked. "Sent" evidence wins over "not sent" evidence, so a read timeout
that sits next to a refused connection in the chain is `:sent_no_response`.

A stream that fails after it began carries the tokens the provider had reported (`error.usage`, with `partial: true`). Anthropic
reports input tokens at `message_start`; OpenAI's `response.failed` event carries a usage object when it has one. When the
provider reported nothing, `usage` is `nil` (unknown), never zero.

### Idempotency

`idempotency_key:` is sent in the provider's idempotency header when the provider has one (`Provider::Base::IDEMPOTENCY_HEADER`).
**None of the built-in providers does** (checked against the Anthropic API reference 2026-12-19; no OpenAI or xAI documentation was found), so the
key is not sent, `Response#idempotency` and `ProviderError#idempotency` are `:unsupported`, and a `:sent_no_response` failure stays not retryable.
A custom provider (or a future built-in one) that sets `IDEMPOTENCY_HEADER = "Idempotency-Key"` gets the key sent on every attempt, including the
SDK's own retries, and `:sent_no_response` failures become retryable.

### Sampling

`sampling: { temperature:, top_p:, seed: }` is validated per provider and either sent or refused with `ConfigurationError` **before any request**.

| Provider | temperature | top_p | seed |
|---|---|---|---|
| Anthropic (API version 2026-10-21) | refused (400 on every model) | refused | refused (no seed) |
| OpenAI `/v1/responses` | yes, except on reasoning models (`o*`, `gpt-5*`, `gpt-6*`) | same | refused |
| xAI | yes | yes | yes |

`top_k` is not accepted anywhere. Values must be finite numbers (`seed`: an Integer). `Response#conditions[:sampling]` records what was sent.

## Finish reasons

Each provider says why it stopped in its own words. The gem keeps those words (`raw_finish_reason`, always a String)
and maps them onto one vocabulary, `ActiveAI::Response::FINISH_REASONS`:

| Unified | OpenAI | Anthropic |
|---|---|---|
| `:complete` | `completed` (xAI: `stop`) | `end_turn`, `stop_sequence` |
| `:truncated` | `max_output_tokens` (xAI: `length`) | `max_tokens`, `model_context_window_exceeded` |
| `:tool_use` | a completed response that called a tool (xAI: `tool_calls`) | `tool_use` |
| `:refused` | `content_filter`, or a `refusal` in the output | `refusal` |
| `:other` | anything unrecognised | `pause_turn`, anything unrecognised |

A provider's `last_finish_reason`, `last_raw_finish_reason`, `last_model` (the model that actually served the
request, which can differ from the one asked for) and `last_refusal` describe its most recent call. A custom
provider gets the mapping by defining a `FINISH_REASONS` constant and setting `@last_model` and
`@last_raw_finish_reason`; without them its responses report `finish_reason: :other`.

---

## Effort

One setting says how hard a model should think, whatever model the agent runs on:

```ruby
class SummaryAgent < ApplicationAgent
  effort :low        # :low, :medium or :high; anything else raises ArgumentError
end
```

Leave it out and every provider keeps its own default. For one instance, override `resolved_effort` (like `resolved_max_tokens`). The value reaches the provider as `params[:effort]`, one of `"low"`, `"medium"`, `"high"`.

| Provider | Sent as | Which models | When `effort` is not set |
|---|---|---|---|
| OpenAI | `reasoning: { effort: }` | models that reason (`o1`..`o9`, `gpt-5`, `gpt-6`); never to others | `"low"` (`OpenAI.default_reasoning_effort`) |
| Anthropic | `output_config: { effort: }` | Opus 4.5 and later, Sonnet 4.6 and later, Haiku 5 and later, Fable, Mythos | nothing sent: Anthropic's own default (`high`, but `medium` on Opus 5.5 and Haiku 5.5) |
| xAI | not sent, no error | Grok on chat completions does not take it | n/a |

* **`provider_options` wins.** `provider_options openai: { reasoning_effort: "minimal" }` or `anthropic: { output_config: { effort: "max" } }` override `effort`. That is also the way to reach levels outside the three (Anthropic's `xhigh` and `max`, OpenAI's `minimal`) and to force the field onto a model the gem does not recognise.
* **Anthropic and older models.** Claude Haiku 4.5 answers HTTP 400 "This model does not support the effort parameter" if it is sent the field (checked live, 2026-12-11). So the gem sends it only to the model families Anthropic lists as supporting it, and silently leaves it out for any other name (older models, aliases, new families it has not learned). It does not raise: an agent can keep `effort :low` while its model is switched. A new Claude family needs `Provider::Anthropic::EFFORT_MODELS` extended, or `provider_options`.
* **Effort and `max_tokens`.** On Anthropic, effort covers every output token (text, tool calls, thinking), and thinking counts toward `max_tokens` even when it is not returned. On OpenAI reasoning tokens also count. A tight `max_tokens` with a high effort can truncate the answer (see `Response#truncated?`).
* **Prompt caching.** Anthropic can invalidate cached prefixes when the top-level effort changes between requests, so keep it constant within one cached conversation.
