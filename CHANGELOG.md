# Changelog

## 0.5.0

Per-call control and honest failure reporting, for callers that run on someone else's account or must bill what a call spent
(AgenticTeams was the first). Design and reasoning: [docs/decisions/agenticteams-requirements.md](docs/decisions/agenticteams-requirements.md).

### Added
- **Call options** (`ActiveAI.with_call`, `ActiveAI.with_api_key`, `agent.with_call_options`): per-call key, `max_retries`, `timeout`, `deadline`, `idempotency_key`, `redact`, `explain_rejection`, `sampling`, `base_url`. See [docs/call-options.md](docs/call-options.md).
- **`ActiveAI.generate`**: one provider call with exactly the system text, messages and ceiling given, and a required `api_key:`.
- **`ActiveAI::Secret`**: keys print as `[FILTERED]` and refuse `Marshal` and YAML.
- **`ProviderError#phase`** (`:not_sent`, `:sent_no_response`, `:responded`), `retry_after`, `provider_request_id`, `usage`, `idempotency`, `timeout?`, `redacted?`, `cause_withheld?`, `source`, `extra_requests`.
- **`ActiveAI::DeadlineExceeded`**.
- **Usage on failure**: tokens the provider reported before a stream broke, marked `partial: true`; `Response#usage_complete`.
- **`Response#request_digest`, `#idempotency`, `#conditions`** and the `request_digest` field on `agent_request`.
- **Redaction** (`ActiveAI.redact_content=`, `redacting_content`, `redact: true`): an allowlist over every event. See [docs/redaction.md](docs/redaction.md).
- Sampling validation per provider; the idempotency header mechanism (no built-in provider has one).

### Changed
- **`ProviderError#retryable?`**: a failure with no HTTP status was always retryable. It is now retryable when known to be unsent, or when an idempotency key went out; any other no-response failure is not. Callers that retried on `network?` should read `phase`.
- An Anthropic stream that ends without a stop reason is now a `ProviderError` (phase `:sent_no_response`), not a short answer.
- `anthropic` SDK 1.50.0 → 2.23.0 (retries 2 by default, `Authorization: Bearer`).
- With a key given for the call, `ProviderError#cause` is `nil` (a provider can echo the key into its body); `source` names the original class.

### Fixed
- The test stub for `Net::HTTP.new` no longer leaves the class without its own `.new` for later tests.
