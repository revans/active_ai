# Call options and `ActiveAI.generate`

Settings for **one call**, as opposed to settings for the app (`config/ai.yml`, the initializer). Added in 0.5.0 for callers that
run on someone else's account, must bill what they spend, or must know exactly what a call did: an evaluation service, a
billing ledger, a multi-tenant app.

Nothing here is read from a config file or `ENV`, and nothing is stored: a call's options live as long as the call.

## Three ways to set them

```ruby
# 1. One call with exactly what you give it and nothing else (see "ActiveAI.generate" below)
ActiveAI.generate(provider: :anthropic, model: "claude-haiku-5-5", api_key: org.anthropic_key,
                  system: prompt.body, messages: [ { role: "user", content: example.input } ],
                  max_tokens: 500, max_retries: 0, timeout: 30, deadline: 45, redact: true)

# 2. A block: every ActiveAI call made inside it, on this thread or fiber
ActiveAI.with_call(api_keys: { anthropic: org.anthropic_key }, max_retries: 0, deadline: 30) { MyAgent.new(message: "hi").generate }
ActiveAI.with_api_key(anthropic: org.anthropic_key, strict_keys: true) { agent.generate }   # key only: shorthand

# 3. One agent instance
MyAgent.new(message: "hi").with_call_options(api_key: org.anthropic_key, max_retries: 0).generate
```

Blocks nest; an inner one overrides an outer one field by field (`api_keys` and `sampling` merge by name). A `Thread` you start
inside a block does **not** inherit it: pass the options again inside the thread.

## The fields

| Field | Meaning | Default when not set |
|---|---|---|
| `api_keys` / `api_key` | The key this call uses, per provider. Wins over `api_key_resolver`, credentials and `ENV`. | The app-wide key |
| `strict_keys` | `true`: a provider with no key in `api_keys` raises `ConfigurationError` instead of using the app-wide key. | `false` |
| `max_retries` | Retries the **SDK** makes on its own. `0` means the call is one HTTP request. | The SDK's own (Anthropic: 2) |
| `timeout` | Seconds one request may take. | The SDK's own (Anthropic: 600) |
| `deadline` | Seconds the whole call may take, across every request it makes. Past it: `ActiveAI::DeadlineExceeded`. | None |
| `idempotency_key` | Sent in the provider's idempotency header, if it has one. None of the built-in providers does: see [providers.md](providers.md#idempotency). | None |
| `redact` | `true`: no prompt, answer or error text in events, logs or error messages. See [redaction.md](redaction.md). | The app-wide setting (off) |
| `explain_rejection` | `false`: OpenAI's second request, made to read a cut-off error body, is not sent. | `true` |
| `sampling` | `{ temperature:, top_p:, seed: }`, for providers that take them. See [providers.md](providers.md#sampling). | Not sent |
| `base_url` | Send the call to another host (a gateway, or a test server). | The provider's own |

An unknown option, a blank key, a negative `max_retries`, a non-positive `timeout` or `deadline`, an idempotency key that is not
1 to 255 printable ASCII characters, and a bad `sampling` are all `ArgumentError`, raised before any request is made.

### Keys

- Keys are held in `ActiveAI::Secret`. `inspect`, `to_s`, `to_json` and `as_json` all give `[FILTERED]`, and it refuses `Marshal` and
  YAML, so a key cannot reach a log, a cache or a job queue by accident. `secret.reveal` returns the value; only the provider
  calls it.
- Two threads running at once, each with its own key, each send only their own: the key is read per call, and each call builds its
  own client. There is no client shared between calls.
- A key you give for a call is scrubbed from error text even if the provider echoes it back. The original SDK exception is also
  withheld (`error.cause` is `nil`, `error.cause_withheld?` is true, `error.source` names its class), because its message and
  body carry the provider's text.

### Time

`timeout` limits one request; `deadline` limits the call. For a call that makes several requests (a tool loop), the request
timeout used is the smaller of `timeout` and the time left. A stream that keeps trickling bytes would never trip a socket timeout,
so the deadline is also enforced by a timer around the request.

When the deadline ended the call you get `DeadlineExceeded` (a `ProviderError`, `timeout?` true, `deadline` set). When the
request timeout fired first you get the plain `ProviderError` with `timeout?` true. Both carry the `phase`.

## `ActiveAI.generate`

One provider call with exactly what you give it. **Left out on purpose:** prompt files, memory recall and injection, skills,
tools, source files, temporal context, orchestration, and the tool loop. It makes one provider request: no model-list lookup,
no second request.

```ruby
response = ActiveAI.generate(provider:, model:, messages:, max_tokens:, api_key:, system: nil, effort: nil, provider_options: nil, **call_options)
response.text
response.usage            # { input_tokens:, output_tokens:, ... }
response.request_digest   # "sha256:..." of what was asked
response.conditions       # the settings the call ran under (never a key)
```

- `api_key:` is **required**. A job that forgets it cannot quietly spend the app's own key. `api_key: :config` says, on purpose,
  that the app-wide key is the one to use.
- `max_tokens:` is required and must be a positive Integer. `:unlimited` is refused: for Anthropic it costs a second request.
- `messages:` are `{ role:, content: }`, role `user` or `assistant`, content a String or an Array of content blocks, the first from
  the user. String or symbol keys. Bad input is an `ArgumentError`.
- The wire body is exactly: the model, the system text, the messages, the output ceiling, and the stream flag. `effort` and
  `provider_options` appear only when you pass them.
- `request_digest` is a SHA-256 over the canonical request (model, system, messages, tools, ceiling, effort, schema, options),
  stable under key order, and the same for two calls that asked the same thing, whatever their timeout or retry settings.

## What a failure tells you

```ruby
rescue ActiveAI::ProviderError => error
  error.phase               # :not_sent | :sent_no_response | :responded
  error.status              # nil when nothing came back
  error.retry_after         # seconds, from Retry-After / retry-after-ms; nil when absent, malformed, or over 86400
  error.provider_request_id # the provider's request id, for a support ticket
  error.usage               # tokens the provider reported, marked partial: true if the stream was cut; nil when unknown
  error.idempotency         # :sent | :unsupported | nil
  error.retryable?          # see below
  error.timeout?
end
```

`phase` is the question a ledger asks: **was I billed?**

| Phase | Meaning | Examples |
|---|---|---|
| `:not_sent` | The request never left the machine. Safe to retry. | Refused connection, DNS failure, connect timeout, unreachable host, TLS handshake failure |
| `:sent_no_response` | The request may have been received and billed. | Read or write timeout, connection reset, broken pipe, stream cut after it began, a stream that ended without finishing |
| `:responded` | The provider answered with an error status. | 400, 401, 429, 500 |

**Unknown means sent.** A failure that cannot be placed is `:sent_no_response`; `:not_sent` is claimed only for causes known to
happen before a request is written. A wrong `:not_sent` is a double charge, a wrong `:sent_no_response` is a lost retry.

`retryable?`: true for 429 and 5xx; false for any other status; with no status, true for `:not_sent`, and for `:sent_no_response`
only when an idempotency key went out in a header the provider honors.

> **Behavior change in 0.5.0.** A failure with no HTTP status used to be always retryable (`network?`). It is now retryable only
> when it is known the request was not sent (or is idempotent). Code that retried every `network?` error should read `phase`.

`Response` also gains `usage_complete` (false when a failed turn's usage is missing or partial), `request_digest`,
`idempotency` and `conditions`: see [response.md](response.md).
