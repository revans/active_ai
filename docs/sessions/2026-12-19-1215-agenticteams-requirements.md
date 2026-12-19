# Session 2026-12-19: AgenticTeams requirements (R1 to R10) built into active_ai 0.5.0

## Summary
Read the AgenticTeams brief, checked its "to confirm" items against the source and the docs, wrote an addendum, updated the Anthropic SDK (1.50.0 → 2.23.0), ran live Anthropic calls, then built R1 to R10 on branch `agenticteams-requirements` (worktree `worktrees/active-ai-agenticteams`). Suite on the branch: 935 runs, 3387 assertions, 0 failures. Nothing pushed. Master has the SDK update, the briefs and the addendum concerns (`93fa7f5`, `91a2dda`, `befaa4d`).

## What was built and why
- Per-call options, `ActiveAI.generate`, `Secret`: a caller on someone else's account needs its own key, one request, a deadline, and no content in logs. (`docs/call-options.md`)
- `ProviderError#phase` and `retryable?` rewrite: a ledger must know whether a failed call was billed. Unknown means sent.
- Redaction as an allowlist over every event. (`docs/redaction.md`)
- Usage on failure, `usage_complete`, `request_digest`, `conditions` on the Response.
- A real-socket fake provider server, used for the wire tests of all three providers.
- Decision log: `docs/decisions/agenticteams-requirements.md` (D1 to D24). Changelog and version 0.5.0.

## Alternatives rejected (Do Not)
- Do not treat any no-response failure as `:not_sent` unless its cause is in the known list; a wrong `:not_sent` double-bills.
- Do not keep the SDK exception as `cause` when a key was given for the call: the provider can echo the key, and `full_message` prints the cause.
- Do not rely on a socket timeout for a streaming deadline: it restarts on every byte.
- Do not make `max_retries: 0` the gem-wide default: it would change every app silently.

## Discoveries (Q → A)
- Does the SDK 2.23 send `x-api-key`? No: `Authorization: Bearer`. My earlier claim was wrong; fixed in the branch's addendum, master's copy still wrong.
- Does any provider honor an idempotency key? None found (research). Mechanism built, all three `:unsupported`.
- Why did the full suite fail only after the new tests? `test/support/net_http_stub.rb` removed `Net::HTTP`'s own `.new`; fixed to restore it.
- Why did an Anthropic cut stream look like an answer? No stop-reason check; now an error.

## Assumptions
- OpenAI reasoning models are matched by `/\A(o\d|gpt-5|gpt-6)/` (guess; new families will need adding).
- TLS handshake errors are recognised by message text (guess; OpenSSL wording).

## Where I struggled
- Wrong auth-header claim, found by a live capture. A `Failure.chain` bug (stopped at a nil cause) and a hung test run (trickling stream with no overall deadline) were found by tests, not by reading.

## Open
- Merge the branch to master (Robert's call); master's addendum still carries the `x-api-key` error.
- One live call through `ActiveAI.generate`; live streaming, tools, OpenAI and xAI were not run (fake server only).
- Robert pasted three API keys into the chat; they should be rotated.
