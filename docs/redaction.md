# Redaction

For apps that handle other people's content: no prompt, answer, tool input or provider error text in events, log lines or error
messages. Off by default (events keep carrying everything, as before).

```ruby
ActiveAI.redact_content = true                       # everything, until turned off
ActiveAI.redacting_content { agent.generate }        # a block, on this thread or fiber
ActiveAI.generate(..., redact: true)                 # one call
agent.with_call_options(redact: true).generate       # one agent
```

## What changes

Redaction is an **allowlist** applied to every `*.active_ai` event as it fires, including keys the payload gets after the event
starts (`agent_complete` fills in its payload at the end, and ActiveSupport adds `:exception`). A key nobody has listed is dropped,
so a content key added to an event later cannot leak.

| Kept as is | Replaced by a count or name | Dropped |
|---|---|---|
| ids (`run_id`, `span_id`, ...), timings, `usage`, `model`, `provider`, `finish_reason`, `final`, `status`, `request_digest`, `redacted` | `messages` → `messages_count`; text → `text_length`; `system` → `system_length`; `tools` → `tool_names`; `skills` → `skill_names`; `tool_calls` → id and name only; `error` and `exception` → class name only | the prompt, the answer, tool inputs and results, source files, response schema, provider options, raw events, `exception_object` |

- `ProviderError#message` and `provider_message` are generic (status, phase and type survive; the provider's words do not).
  `cause` is `nil`, so the SDK's message cannot be reached through it, and `redacted?` is true.
- Log lines say how many messages and tools a request had, not what they were.
- A failed tool logs only its exception class.
- OpenAI's second request, made to read a cut-off error body, is not sent: its only purpose is to read the provider's text.
- `Response#text` is still the answer. The Response is yours; redaction covers what you did not ask to receive.

## What it does not cover

- The request itself still goes to the provider with its content. Redaction is about what you keep.
- `capture_raw` is separate: a raw capture, if you turn it on, is yours to protect.
- Subscribers that read `response` objects you hold, or that you write to read other things, are yours.

## Redaction is per thread

`redacting_content` and `with_call(redact: true)` apply to the thread or fiber that opened the block. Another thread's events
are not redacted by it.
