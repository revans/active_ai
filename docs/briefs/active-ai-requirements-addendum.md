# Addendum to "What AgenticTeams needs from `active_ai`"

Written 2026-12-19, after the brief (`active-ai-requirements.md`). The gem was read at version 0.4.0, commit 99b28b9, with anthropic 1.50.0 and ruby-openai 8.3.0 from `Gemfile.lock`. Everything here comes from reading source and docs. Nothing was run, no call was made, and the gem was not changed. Labels as in the brief: **read** (I saw the code), **absent** (I searched and found nothing), **to confirm** (not checked).

This addendum settles some of the brief's "to confirm" items and adds findings the brief did not have. Where it disagrees with the brief, this addendum is the newer reading.

## R1. Retries and timeouts

- **Anthropic retries on its own (read).** `Anthropic::Client` defaults to `DEFAULT_MAX_RETRIES = 2` and `DEFAULT_TIMEOUT_IN_SECONDS = 600.0` (`anthropic-1.50.0/lib/anthropic/client.rb:32-35`). `max_retries:` and `timeout:` are accepted by `Client.new` (lines 189-190). The gem builds the client with `api_key:` only (`provider/anthropic.rb:328`), so a failed request is retried up to twice without the ledger seeing it. The brief's concern is real for Anthropic.
- **The fix is in the gem, not the SDK (read).** The SDK accepts the settings; the gem does not pass them.
- **ruby-openai does not retry (read).** A search of `ruby-openai-8.3.0/lib` for "retry" found nothing. The default `request_timeout` is 120 s (`openai.rb:55`), settable as a client option. The xAI provider is assumed to use the same client (**to confirm**).
- **New: the OpenAI provider sends a second request on its own.** `explain_rejection` (`provider/openai.rb:268-285`) resends a rejected request once, not streamed and with `max_output_tokens: 16`, to get the provider's full error text. It runs for a 4xx other than 408 and 429, when the first error lacks type, code and param and the body is not a Hash. A 4xx is rejected before generation, so double billing is unlikely, but the ledger cannot count the extra request. R1 should include an option to turn it off, and the `Response` should say whether it happened.

## R4. Idempotency

- The Anthropic SDK has an idempotency mechanism (**read**, `internal/transport/base_client.rb:303-306`). It sets a header from `opts[:idempotency_key]`, or generates a `stainless-ruby-retry-…` key, but only when the client was built with an `idempotency_header`.
- Whether the Anthropic client sets `idempotency_header`, and whether Anthropic's API honors it on the messages endpoint: **to confirm**. OpenAI and xAI: **to confirm**. The brief's position stands: confirm from each provider's documentation before promising anything.

## R5. A key for this call

- Confirmed: `api_key_resolver.call(provider)` takes the provider name only. The order is resolver, then Rails credentials, then `ENV["<PROVIDER>_API_KEY"]` (**read**, `configuration.rb:19-30`).
- The client is memoized in `@client` on the provider instance (**read**, `provider/anthropic.rb:319-328`; the OpenAI and xAI providers do the same).
- **Still to confirm, and it decides the isolation risk:** whether a provider instance is created per agent call (`provider_instance` returns `provider_class.new`, `agent/base.rb:~707`) or shared. If it is per call, a per-call key is an argument away. If it is shared, one organization's job could reuse another's client.

## R6. A plain runtime prompt

- `build_system_prompt` returns `@system.presence || self.class._system_prompt` (**read**, `agent/base.rb:587`). I found no memory recall, temporal context or prompt-file lookup in `agent/base.rb`.
- The provider params are built from `system`, `skills`, `source_files`, `tools`, `max_tokens`, `effort`, `response_schema`, `options` and `cacheable` (**read**, `agent/base.rb:429-431, 473`). An agent with none of skills, source files and tools set should send the system string and messages only. This has not been proven; the brief's capture test would prove it.
- Still to confirm: how `@system` is set from outside the class.

## R7. Silencing content

- **There is no switch (read).** Events carry content by design:
  - `agent_request`: `messages`, `system`, `skills`, `source_files`, `tools`, `response_schema`.
  - `agent_complete`: `messages`, `system_prompt`, `response`, `tool_calls`.
  - `agent_turn`: `text` and tool-call `input`.
- **The built-in log subscriber is documented as ids and counts only** (`docs/instrumentation.md`, section "Tying prompts, answers and logs together"). That is the docs' claim; I did not read `log_subscriber.rb` to confirm it.
- **The event log generator stores full payloads.** `EventLog#filter_payload` (`event_log.rb:75`) is an override hook, so an app can redact, but there is no per-call or global setting in the gem.
- **New: the error path leaks content.**
  - `agent_turn` sets `error:` to `"#{error.class}: #{error.message}"` (`agent/base.rb:457`).
  - A `ProviderError` message includes the provider's own text, and a provider may quote the offending input in a 400.
  - `Rails.logger.error` calls print `error.message` (`agent/base.rb:654`, `concerns/streamable.rb:81`).
  - So dropping the content keys is not enough. The mode must also blank or hash `provider_message` and the message in `error:` and in those log lines.
- **Change to the test:** run the marker-string test on a failing call as well as a successful one, with a stub that returns the marker in its 400 body.
- `capture_raw` is off by default and can be set globally or for a block on the current thread (**read**, `active_ai.rb:92-97`).

## R3. Was the request sent

- **No phase exists today (read).** `network?` is `status.nil?`; `retryable?` is `network? || rate_limited? || status.to_i >= 500` (`errors.rb:31-35`).
- **Exposure:** `retryable?` is true for a read timeout after the request was written, which may already be billed. Anyone using `retryable?` today can double-charge.
- **Anthropic path:** only `::Anthropic::Errors::Error` is rescued (`provider/anthropic.rb:69,91`), then `provider_error_from`. Its Faraday branch does not apply, so any failure with no status becomes a `ProviderError` with the SDK's message and nothing to tell a refused connection from a read timeout. **The SDK's classes (read, `anthropic-1.50.0/lib/anthropic/errors.rb` and `internal/transport/pooled_net_requester.rb:179-182`) separate less than R3 needs:**
  - A failure with no response is one of two classes. `APITimeoutError` (a subclass of `APIConnectionError`) is raised for any `Timeout::Error`: waiting for a pooled connection, opening, reading, or passing the overall deadline. `APIConnectionError` is raised for any other `StandardError` in the request: refused connection, DNS, TLS, a reset after write.
  - So the class alone cannot give `:not_sent` versus `:sent_no_response`. A timeout may be either; a connection error may be either.
  - Both are raised from a `rescue`, so Ruby sets `cause` to the original exception (Net::OpenTimeout versus Net::ReadTimeout, `Errno::ECONNREFUSED`, `SocketError`, `OpenSSL::SSL::SSLError`). The adapter can map from `error.cause.class`. This is Ruby's rule and was not run against the SDK; the brief's table-driven test would confirm it.
  - The error also carries `request:`. It is nil when the failure came before the request was built (for example, waiting for a pooled connection), which is a sign of `:not_sent`. A non-nil request does not prove it was written: the connection can fail after the request is built and before any byte leaves.
  - **Conclusion:** with the SDK as it is, `:not_sent` can be claimed only for specific causes (`ECONNREFUSED`, DNS failure, `Net::OpenTimeout`, TLS failure, pool wait). Everything else with no response, including `Net::ReadTimeout` and any other cause, has to be `:sent_no_response`. That is the safe direction for money. Anything the table cannot place should default to `:sent_no_response`, never `:not_sent`.
  - Once a response has begun, an error while reading the body (a stream) comes from the same requester. I did not trace what class it surfaces as; a stream cut after the first byte must be treated as `:sent_no_response` at least.
- **OpenAI and xAI path:** `::OpenAI::Error` and `Faraday::Error` are rescued. A Faraday error with no status goes to `network_failure` ("Network error: …"). Faraday separates `ConnectionFailed` from timeouts, but the gem discards that, and `ConnectionFailed` can also be raised for a reset mid-request, so the mapping needs a stubbed-transport table to be trusted.
- **Streams:** a failure partway publishes the text so far with `interrupted: true`, but the `ProviderError` carries no usage (R8) and no phase.

## R2. Reading `Retry-After` (partly settled)

- Anthropic's `APIError` keeps `status`, `headers` and `body` as readable attributes (**read**, `errors.rb`), so the headers are available to the gem for an HTTP error; `provider_error_from` simply never reads them. The SDK itself parses `retry-after-ms` and `retry-after` for its own backoff (`internal/transport/base_client.rb:369-377`), but that code is private, so the gem would parse the header itself.
- A connection or timeout error has no response, so `retry_after` is nil there.
- OpenAI and xAI: the Faraday error's response hash may carry headers; **to confirm**.
- Reading response headers only keeps the brief's rule against leaking request headers or body.

## SDK versions (checked 2026-12-19)

The addendum above was written against anthropic 1.50.0. `bundle outdated` showed `anthropic` 2.23.0 (a new major) and `ruby-openai` 8.3.0 already current. `Gemfile.lock` was updated to anthropic 2.23.0 (also standardwebhooks 1.1.0 to 1.4.2, connection_pool 3.0.2 to 3.0.3 and a new opentelemetry-api 1.12.0 as dependencies). The `.gemspec` still names both gems with no version constraint.

- **Tests:** the suite passes on both: 747 runs, 2694 assertions, 0 failures, before and after. The suite stubs the providers, so this shows the gem still loads and its own code still runs against the new error and client classes. It does not show a live call works; see the live results below.
- **R1 is unchanged.** `DEFAULT_MAX_RETRIES` is still 2 and the default timeout is still 600 s. New: `stream_idle_timeout`, default 300 s, so a stream that receives no data for 5 minutes now raises a timeout. `Client.new` also takes `middleware:` and `proxy:`.
- **R3 is slightly better, not solved.** There are still two no-response classes (`APITimeoutError`, `APIConnectionError`). The messages now say what happened ("timed out after Ns", "timed out ... without receiving data", "Connection to HOST failed: REASON"), and `cause` is kept when the error is re-raised from the requester's fiber. A retry middleware hook (`RetryableError`) moved but is unchanged in purpose. The conclusion above still stands: map from `error.cause.class`, default to `:sent_no_response`.
- **R2 is easier.** `APIError` now has `request_id` (from the `request-id` header) and `workspace_id`, besides `headers`. `provider_request_id` for a failed Anthropic call can come from `error.request_id`. `Retry-After` is still parsed privately by the SDK, so the gem would read it from `error.headers`.
- **R4 is unchanged:** the idempotency header mechanism is still opt-in at client construction.
- **Errors are richer:** `APIStatusError` gains `api_message`, `error_code` and `details`, and has more error classes keyed by status and error code. `type` changed from an attribute to a method. The gem reads `status` and `body` only, so it is unaffected, but its `error_details` could use `error_code`.
- **Breaking in 2.0.0:** "support for new API version 2026-10-21" (the changelog says nothing more). The gem's tests pass, and two live calls on 2026-12-19 succeeded (see below).
- **Auth header (corrected 2026-12-19, ran it against a local test server):** an earlier version of this line said 2.23.0 still sends `x-api-key`. That was wrong. 2.23.0 sends `Authorization: Bearer <key>` and `anthropic-version: 2026-10-21`. A request with no key got a 401 "x-api-key header is required" because the SDK sent no auth at all, and a first key got a 401 "invalid x-api-key": the API words both in terms of `x-api-key`. A second key was accepted, so Bearer works against the live API.
- **Live results (fact, ran them):**
  - Raw SDK, `max_retries: 0`, `claude-haiku-5-5`, `max_tokens: 16`, prompt "Say ok": returned "ok", usage 12 input and 4 output tokens.
  - Through the gem: an `ApplicationAgent` subclass (`provider :anthropic`, the same model, `max_tokens: 16`) with `new(message: "Say ok").complete` returned "ok". `complete` returns a String, so I did not capture model or usage on this path.
  - Both calls used 2.23.0. Both keys were passed inline for one command each and written nowhere.
- **Not covered by a live call:** streaming, tool calls, structured output, and the OpenAI and xAI providers. The 747 stubbed tests pass, but they do not exercise those against the new SDK.

## Changes to the brief

1. R1: add the OpenAI resend on rejection (an option to turn it off, and report it on the `Response`).
2. R7: add the error path (`provider_message`, `error:` and the log lines), and run the marker test on a failing call.
3. R3: the Anthropic SDK has only two no-response classes, so the mapping must use `error.cause.class` and `request:`, and must default to `:sent_no_response`. Add a test that a read timeout is never `:not_sent`.
4. R5: add "is a provider instance per call?" as the question that decides the isolation risk.
5. Move R1, R3 and R5 first in any order, as the brief already says. R1 is the cheapest: the settings already exist in the SDK.

## Concerns to keep in mind when building these (judgment from reading the source, 2026-12-19; none of it tested)

The aim is that existing apps keep working and the evaluation feature gets the strict behavior. Each item says what to do about it.

1. **Safer defaults change behavior for current users.**
   - `retryable?` is true today for any failure with no status. Making it false for `:sent_no_response` fixes a double-charge risk, but an app that relies on the old value will stop retrying those errors. Ship it with a changelog note and a version bump, and say which errors changed.
   - `max_retries: 0` must be per call and opt-in. As a default it would remove the SDK's retry resilience for every ordinary user.
   - The default timeout for generation should stay as it is unless the caller sets one.
2. **Content-silencing is a trade, so it stays a switch and never a default.**
   - In that mode the event log cannot rebuild a request, and `AIEvent.request_for` (from `active_ai:event_log`) depends on content. Say so in the docs, and keep the ids and a digest so a request can still be matched.
   - The mode must cover the error path too (`provider_message`, `agent_turn`'s `error:`, and the `Rails.logger.error` lines), not only the content keys. Test it with a failing call.
3. **Per-call key (R5) must make the safe path the only path for evaluation.**
   - A thin wrapper that leaves the global resolver and the memoized `@client` available is an easy way to leak one organization's key to another's job.
   - Before building, check whether a provider instance is created per call or shared (`provider_instance` returns `provider_class.new`). If it is shared, the per-call key needs its own client, never the memoized one.
   - The key must not reach the `Response`, events, logs or job arguments.
4. **R3 defaults to the unsafe-looking side on purpose.** Anything the mapping cannot place is `:sent_no_response`, never `:not_sent`. A wrong `:not_sent` means a double charge. A wrong `:sent_no_response` only means a missed retry. Add the test that a read timeout is never `:not_sent`.
5. **More code means more upkeep, and stubs do not prove live behavior.** Per-call keys, phases and a silent mode touch both providers and every event. The SDK upgrade showed that 747 stubbed tests passing says little about a live call. For each requirement, add at least one test against a stubbed transport, and run one live call by hand before release.
6. **Hidden requests are the real danger, so count them.** The Anthropic SDK retries on its own, and the OpenAI provider's `explain_rejection` resends a rejected request. Any code path that can send a second request must either be switchable off per call or report that it did. Look for others before declaring R1 done.
7. **The gemspec has no version bounds.** Both SDKs are unconstrained, so a user's `bundle update` can move the SDK under the gem. Consider `~> 2.0` for anthropic, and re-run the live checks when either SDK changes major version.
8. **Order, as in the brief:** R1, R3 and R5 first, then R2, R6 and R7, then the rest. Nothing should make a live evaluation call before R1, R3 and R5 are in and tested.
9. **Do not break the safe parts.** The brief lists what must not change: `Response` fields, the `ProviderError` fields, truncation and refusal as ordinary responses, the unified `effort` setting and the `TestHelper` stubs. Run the full suite after each requirement, not at the end.

## Not checked

R2 for OpenAI and xAI, R8, R9, R10, the xAI provider's client, `log_subscriber.rb`, and how `@system` is set from outside. No test or call was run.
