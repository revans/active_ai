# What AgenticTeams needs from `active_ai`

Written 2026-12-19 for Robert, who owns the gem (`~/Work/FounderRow/active_ai`, read at version 0.4.0, commit 99b28b9). AgenticTeams will send every model call through `active_ai` (decision, 2026-12-19). This lists what the gem lacks for that use. It is a specification for changes to the gem. **The gem has not been changed and no team may change it**; E11 (`docs/Evals/briefs/E11-active-ai-adapter.md`) builds the adapter and works around whatever is not here yet.

## Method and a correction
What is written below was read in the gem's source and docs; none of it was run, and no call was made. Confidence per item is marked: **read** (I saw the code), **absent** (I searched and found nothing, which does not prove it is absent), **to confirm** (I could not tell).

**Correction to what I said earlier:** I said the provider classes use short fixed read timeouts. That was wrong for generation. The 5 and 10 second timeouts at `provider/base.rb:50` and `provider/anthropic.rb:29` belong to the model-list fetch only. For generation, the Anthropic and OpenAI clients are built with only the key (`provider/anthropic.rb:328`, `provider/openai.rb:298` with an empty `client_options`), so the SDKs' own default timeouts and retry behavior apply, and the gem neither sets nor reports them. That is the first requirement below.

## Why these matter (the product's rules)
The evaluation feature spends an organization's money and holds a prompt's distribution while it works. Its ledger (E4, `app/models/evaluation/provider.rb`) must never resubmit a call that may already have been billed, must keep an unknown cost in the cap, must stop on a deadline, must never leak a key or a prompt body, and must use the key of the organization that is paying. Each requirement serves one of those rules.

## Requirements

### R1. No hidden retries, and a deadline per call (must have)
- **Need:** a per-call way to set the SDK's `max_retries` (to 0) and the connection, read and overall timeouts, for the Anthropic and OpenAI/xAI clients, with the values reported on the `Response` (or in the instrumentation event) so a ledger can record what was used. A call that passes its overall deadline raises one documented error.
- **Why:** an SDK that retries a request on its own can bill twice, and the ledger cannot see it. A fixed default timeout may cut a long generation, or never fire. (Anthropic's and OpenAI's SDKs retry by default as far as I know: **to confirm** against the SDK versions the gem pins.)
- **Status:** the clients are created with the key only (**read**). No per-call timeout or retry setting found (**absent**).
- **Test:** a stubbed transport that answers 500 then 200 results in exactly one request when `max_retries: 0`; a transport that never answers raises the deadline error within the deadline plus a small margin.

### R2. `retry_after` on a provider error (must have)
- **Need:** `ActiveAI::ProviderError#retry_after` in whole seconds, read from the `Retry-After` header (and the provider's own reset headers where the provider documents them), or nil when none was sent. Also keep the provider's request id from the error response headers when present (`provider_request_id`).
- **Why:** the ledger honors the provider's wait and must not guess. It accepts 0 to one day or nil.
- **Status:** the error keeps status, message, type, code and param, and deliberately reads only the status and body, never headers (**read**, `provider/base.rb:158-168`). There is no `retry_after` (**absent**). Reading headers is compatible with the "never leak request headers or body" rule: only response headers are read.
- **Test:** a 429 with `Retry-After: 7` gives `retry_after == 7`; a 429 with none gives nil; a malformed value gives nil; the key is never in the message.

### R3. Say whether the request was sent (must have)
- **Need:** `ProviderError#phase` with one of `:not_sent` (the failure happened before any byte of the request left: DNS failure, refused connection, TLS failure, bad key before dispatch), `:sent_no_response` (the request was written and no response arrived: read timeout, connection reset), `:responded` (an HTTP status came back). Keep `network?`, `retryable?` as they are. Make `retryable?` false for `:sent_no_response` unless a caller-supplied idempotency key (R4) was used.
- **Why:** today a failure with no status is one case, `network?` (**read**, `errors.rb:31`), and `retryable?` is true for it. A read timeout after the request was sent may already be billed; retrying it is a double charge. A refused connection is safe to retry. The ledger needs to tell them apart; guessing from the exception class is fragile.
- **Test:** table of SDK exceptions (connection refused, DNS failure, TLS error, open timeout, read timeout, connection reset after write, a 4xx, a 5xx) mapped to the expected phase.

### R4. A caller-supplied idempotency key (should have; must have where the provider supports it)
- **Need:** `generate(idempotency_key: "...")` (or `provider_options`), sent in the header or field each provider documents, and an honest statement in the docs of which providers honor it. Where a provider has no such feature, say so and have the call refuse nothing silently.
- **Why:** with a key, the ledger can safely retry an ambiguous timeout. Without one it must mark the call unknown and keep the spend in the cap forever (P-239).
- **Status:** none found (**absent**). Which of Anthropic, OpenAI and xAI honor an idempotency header on the endpoints the gem uses: **to confirm** from the providers' own documentation; I have not looked.
- **Test:** the same key on two calls sends the same header value; a provider without support makes the gem report `idempotency: :unsupported` on the Response.

### R5. A key for this call, not a global lookup (must have)
- **Need:** a documented, thread-safe way to give one call its own credential: `Agent.new(..., api_key: key)` or `ActiveAI.with_api_key(provider => key) { ... }`, taking precedence over `api_key_resolver`, credentials and ENV. The key is never stored on the Response, logged, put in an event, or in a job argument by the gem.
- **Why:** evaluation calls run in background jobs with no `Current.account`; the existing example resolver (`Current.account&.api_key_for(provider)`, `docs/credentials.md`) cannot work there, and a process-wide setting would let one organization's job use another's key.
- **Status:** the key is resolved through a global `ActiveAI.config.api_key_for(provider)` and cached in `@client` per provider instance (**read**, `provider/anthropic.rb:319-328`). A per-call credential: **to confirm** (the `api_key_resolver` is called with the provider name only).
- **Test:** two threads call two organizations' keys at the same time and each request carries only its own key; a stub proves the key appears in no log line, event payload or response.

### R6. A plain runtime prompt that touches nothing else (must have)
- **Need:** one documented entry point that takes a system string, a list of messages, a model, an output ceiling and optional `effort`/`provider_options`, and makes exactly one provider call: no prompt file lookup, no memory recall or injection, no skills, no tools, no temporal context added, no orchestration. Reports the exact text sent (as a digest, not the text) so the ledger's request fingerprint can be checked.
- **Why:** the prompt under test is the product's own text (a database row), and the test case input is a fixture. Anything the gem adds to the system prompt changes the thing being measured.
- **Status:** `build_system_prompt` returns `@system.presence || self.class._system_prompt` (**read**, `agent/base.rb:587`) so a runtime system string seems possible, and `REQUEST_SETTINGS` lists `system` (**read**, line 473). How it is set from outside, and what else is added (memory, temporal context, skills): **to confirm**.
- **Test:** capture the provider params for a call and prove they contain exactly the system string, the messages and the declared settings, nothing else.

### R7. Instrumentation and logging that can be silenced (must have)
- **Need:** a per-call and a global switch that keeps prompt text, example content and answer text out of `*.active_ai` events, the log subscriber and the optional event log, while keeping ids, timings, usage, model, finish reason and status. `capture_raw` stays off unless asked.
- **Why:** spec section 10 forbids example content in analytics, logs and job arguments; raw responses have their own retention.
- **Status:** every turn fires an event with a "full payload" including `system_prompt` (**read**, `agent/base.rb:703`, `docs/instrumentation.md`). A way to omit content per call: **to confirm**.
- **Test:** subscribe to all `*.active_ai` events and the logger during a call whose prompt contains a marker string; the marker appears in none.

### R8. Usage on a failed or partial call (should have)
- **Need:** when a provider returns usage on an error response or a stream that ended early, expose it (`ProviderError#usage`), and say explicitly when usage is unknown (nil) versus zero. `Response#usage` should state whether it is complete (every turn reported) or partial.
- **Why:** the ledger settles actual spend; a partial stream that was billed must not look free. E4 keeps unreadable usage as unknown spend at the reservation (safe but costly).
- **Status:** `usage` summed over turns and null when the provider reported nothing (**read**, `docs/response.md`). On errors: **absent**.
- **Test:** a stream that fails after a usage event reports that usage on the error; a response with a missing turn usage says `usage_complete: false`.

### R9. Controlled sampling where the provider allows it (nice to have)
- **Need:** documented pass-through for `temperature`, `top_p` and `seed` (per provider, with a table of which model families reject them, as with GPT-6 reasoning models) and the served model revision (`Response#model`, already present) so a comparison can say what conditions it ran under.
- **Why:** spec section 7 calls a run with different conditions "Different test conditions".
- **Status:** `provider_options` exists (**read**); which sampling parameters are forwarded and validated: **to confirm**.

### R10. A published contract for an adapter's errors (nice to have)
- **Need:** one table in `docs/providers.md` mapping each SDK failure to `ProviderError` fields and `phase`, so that an adapter can be written from the table alone.

## What does not need to change
`Response` (finish reason, served model, usage with cache and reasoning tokens, request id, latency, run id), `ProviderError#status/code/type/param`, truncation and refusal as ordinary responses, the unified `effort` setting, the `TestHelper` stubs. E11 relies on them as they are.

## Order if the work is split
1. R1, R3, R5 (the money and isolation rules) before any live call.
2. R2, R6, R7.
3. R4, R8, R9, R10.

## Until the gem changes
E11 can ship an adapter that treats every failure after a possible send as `unknown`, sets no retry guarantee, passes the key per call only if R5 exists, and refuses to run a live call without R1 and R5 verified by the gem's own tests. Robert decides whether E11 waits for the gem or ships with those limits.
