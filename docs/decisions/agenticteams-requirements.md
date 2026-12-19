# Decision log: the AgenticTeams requirements (R1 to R10)

Built 2026-12-19 on branch `agenticteams-requirements` from [the brief](../briefs/active-ai-requirements.md) and its [addendum](../briefs/active-ai-requirements-addendum.md). Each entry is an issue or question and the answer, with the basis (research, fact, experiment, guess). Docs checked 2026-12-19.

## Providers and the wire

**D1. Does any provider honor an idempotency key?** Answer: none of the three, so all are `:unsupported`. Basis: research. Anthropic's API reference documents no idempotency header; no official OpenAI or xAI documentation was found (only a community thread). The mechanism exists (`IDEMPOTENCY_HEADER`, sent on every attempt) and is tested with a subclass, so a provider that gains one is a one-line change. Reversal: when a provider documents one, set the constant and add a wire test.

**D2. Does Anthropic take `temperature`, `top_p`, `top_k` or a seed?** Answer: no. API version 2026-10-21 returns 400 for the first three on every model, and there is no seed. Basis: research. We refuse them before any request (a `ConfigurationError` that names the setting), so a caller learns without a billed call. OpenAI refuses them on reasoning models (`o*`, `gpt-5*`, `gpt-6*`; a regex on the model name, a guess that new families may need adding). xAI takes all three.

**D3. The brief said the Anthropic SDK sends `x-api-key`.** It sends `Authorization: Bearer` (2.23.0; fact, from the live capture and the SDK source). The addendum was corrected on this branch; master's copy still has the wrong text.

**D4. Which SDK version?** Updated 1.50.0 → 2.23.0 before the work; suite green on both. The 2.x SDK retries twice by default, which is why R1 matters: a "single" call was up to three requests. The gemspec requires `>= 2.0`.

## Failure classification (R2, R3)

**D5. What does an unrecognised no-response failure count as?** `:sent_no_response`. A wrong `:not_sent` is a double charge; a wrong `:sent_no_response` is a lost retry. The cheaper error wins.

**D6. Which causes are `:not_sent`?** Only `Net::OpenTimeout`, `ECONNREFUSED`, `EHOSTUNREACH`, `ENETUNREACH`, `EADDRNOTAVAIL`, `SocketError`, a pool wait timeout, and a TLS error whose message looks like a handshake (`SSL_connect`, certificate verify, wrong version). Other SSL errors (`SSL_read`, unexpected EOF) are mid-connection, so sent. Any "sent" evidence on the chain beats "not sent". Basis: fact (tests build each cause), guess for the SSL message patterns, which depend on OpenSSL's wording.

**D7. How is the cause chain read?** `cause` plus Faraday's `wrapped_exception`, cycle-safe. Found by a failing test: the first walk stopped at the first nil cause and never reached the wrapped `ECONNREFUSED`.

**D8. Which headers give `retry_after`?** `Retry-After` (seconds or HTTP date), then `retry-after-ms`. The providers' rate-limit *reset* headers are not parsed: they are reset times for a window, not a wait the provider asked for. Rounded up. Nil when absent, malformed, negative, in the past, or over 86400 seconds (a ledger honors only a wait it can believe).

**D9. Does `retryable?` change?** Yes, and it is a behavior change (see CHANGELOG): no-status failures were always retryable, which is wrong for a read timeout on a billed call. New rule: 429 and 5xx true; other statuses false; no status true only for `:not_sent`, or `:sent_no_response` with an idempotency key sent; an error with no phase keeps the old rule. Version bumped to 0.5.0 for it.

## Control per call (R1, R5, R6)

**D10. Where does `max_retries` default?** Unset means the SDK's own default; the caller sets 0 for one request. Changing the gem-wide default would silently change every app, so it is opt-in per call.

**D11. How do `timeout` and `deadline` combine?** Request timeout = `min(timeout, time left)`. The timeout is converted to `DeadlineExceeded` only when the deadline was the binding limit. For OpenAI and xAI a Ruby `Timeout` around the request enforces the deadline too, because Faraday's timeout restarts on every byte and a stream that trickles keep-alive lines would never end. The timer raises an `Exception` subclass so no HTTP library's rescue can swallow it. Found by a test that hung the suite.

**D12. A provider instance per turn?** Kept: the client is memoized per instance, and a new instance per turn means a per-call key is never shared. The client is rebuilt on `begin_call` when call options exist.

**D13. Where does a key live?** In `ActiveAI::Secret` end to end; `inspect`, JSON and YAML never show it; `Marshal` and YAML refuse it. `strict_keys` raises instead of falling back to the app-wide key. Two threads with two keys were tested at once against one server.

**D14. Should a per-call key keep the SDK's exception as `cause`?** No. A provider can echo the key into a 401 body, and `full_message` prints the cause. `cause` is withheld whenever a key was given for the call (and under redaction); `source` keeps the original class name. Found by a test that put the echoed key in the server's reply.

**D15. `ActiveAI.generate`: what does it take?** `api_key:` required (`:config` opts into the app-wide key on purpose), so a job that forgets it cannot spend the app's key. `max_tokens:` required and a positive Integer: `:unlimited` is refused because for Anthropic it costs a second request. Messages are validated (roles, content, first from the user). It is `Agent::Base` underneath, so events, usage and the Response are the same as for an agent.

**D16. `base_url` as a call option.** Not in the brief. Added because it is how the tests reach a local server through the real SDKs, and because it serves callers behind a gateway. It is documented; a call option has no effect on app-wide config.

## Honest reporting (R7, R8, R9)

**D17. How is redaction done?** An allowlist applied inside `Instrumentation.fire`, not a denylist: a content key added later must not leak. The payload is a `Hash` subclass whose `[]=` filters, because `agent_complete` writes keys after the event starts and ActiveSupport adds `:exception` the same way.

**D18. What does a redacted error say?** Status, phase and type survive; the message and `provider_message` are generic; `cause` is nil; `agent_turn.error` is a class name.

**D19. OpenAI's second request under redaction.** `explain_rejection` re-sends a request to read a cut-off error body. Under redaction, or with `explain_rejection: false`, it is skipped, and the extra request count is recorded on the error.

**D20. What is `usage` on a failed call?** `nil` when unknown (never zero). Anthropic: the tokens reported at `message_start`, with `partial: true`. OpenAI: `response.failed` usage when present. Chat completions: the accumulator's. Usage from failed turns is added to the run's usage, and `usage_complete` is false when any turn's is missing or partial.

**D21. A cut Anthropic stream.** A stream that ended without a stop reason used to return the short text as an answer. It is now a `ProviderError` with phase `:sent_no_response`, as the OpenAI provider already did. The check is on real SDK messages only, so tests that fake the stream with bare objects are untouched.

**D22. `request_digest`.** SHA-256 over the canonical request, stable under key order; per-call options (timeout, retries) are not in it, so the same question has the same digest across retries. The first `agent_request` event carries it.

## Testing

**D23. How do we test the wire?** A real local TCP server (`test/support/fake_provider_server.rb`) plays each provider, so the real SDKs, sockets, refused connections, hangs, resets and cut streams are exercised, not stubs. Coverage per requirement: happy, sad and really sad (see the test names, prefixed R1 to R9).

**D24. An existing test stub broke the suite.** `net_http_stub.rb` removed `Net::HTTP`'s own singleton `.new` on cleanup, so a later real connection failed ("given 3, expected 1..2"). Fixed to restore the original. Fact: reproduced only when the real-socket tests ran after it.

## Open

- The gemspec now requires `anthropic >= 2.0` (the call options rely on 2.x retry and header behavior); no upper bound.
- One live call through `ActiveAI.generate` has not been run; the live checks (before this work) covered a raw SDK call and an agent call on Anthropic only. Streaming, tools, structured output, OpenAI and xAI were tested over the fake server, not live.
- The reasoning-model regex for OpenAI sampling will need new families.
- Master's addendum still says `x-api-key` (see D3).
