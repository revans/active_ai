---
project: active_ai
date: 2026-12-03
time: 12:31
working_directory: /home/rre/Work/mrgrampz-marketplace/active_ai
previous_session: null
session_id: 7c91a899-209a-4c4b-83a3-1f5f719a9806
session_description: Built ActiveAI::Eval (v1), then raw capture, replay, new-field detection, cost and noise-aware pass-rate baselines, gem 0.2.0 to 0.2.6.
---

# Session: Eval V1 And Raw Capture

## Summary

`ActiveAI::Eval`, a Minitest-based prompt-evaluation framework inside the active_ai gem, was built and pushed (v1, then 0.2.1), then extended in four steps Robert asked for: opt-in raw capture of what providers send back, recording and replay of eval runs, new-field detection against a committed baseline, and cost plus noise-aware pass-rate baselines. The gem is at 0.2.6 (`e4d99ac`) with the offline suite green at 710 runs. The only agreed item not built is `assert_judged`, which Robert put on hold until he says he needs it.

## What We Did

The first part of the session (v1 through 0.2.1) comes from a compaction summary, not from first-hand recall. The 0.2.2 to 0.2.6 part was done in this context window and checked against git.

**v1 (commits 9ff5b68 .. 29a32b7, then d2041e7, 6c15c5a, 38bcadc = 0.2.1):**
- `lib/active_ai/eval.rb`: `ActiveAI::Eval < ActiveSupport::TestCase` with `agent`, `runs`, `pass_rate`, `eval "name"`, `ask`, `agent_versions`; free assertions (`assert_finished/structured/within/contains/excludes/matches/tool_called`). An eval passes when `passed/runs >= pass_rate`.
- Plan first: without `RUN=1` each eval skips with "plan: N real calls".
- `rake ai:eval` (`lib/tasks/ai_eval.rake`), `rake ai:test`, generator `active_ai:eval`.
- Comparison mode (`PROVIDERS=`, `VERSIONS=`, `Variant`, `Scorecard`) that reports and never fails.
- `docs/evals.md` and links from README, evaluation.md, testing.md.
- The `active_ai:evaluation` generator was kept and softened to point at `active_ai:eval`.
- A review (pasted by Robert) was verified and fixed in 6c15c5a: provider errors are `no_answer` runs, kept out of the pass rate; `EVAL_PROVIDER` alone no longer sends a Claude model name to another provider; `Minitest.autorun` is made a no-op by the task; `runs` and `pass_rate` are validated.
- Two real Founder Row prompts (brief-reader, share-summary) were ported as live evals on `claude-haiku-5-5`.

**0.2.2 (49332a2), raw capture:**
- `ActiveAI.capture_raw=` and thread-local `ActiveAI.capturing_raw { }` in `lib/active_ai.rb`.
- `Provider::Base#last_raw` plus `captured_raw { }`; Anthropic keeps `JSON.parse(JSON.generate(message))` on `call` and `stream`; OpenAI and xAI push each stream chunk (OpenAI `call` keeps the response hash).
- `Agent::Base#record_turn` collects one raw entry per turn into `@raw_turns`; `Response#raw` (default `[]`), left out of `as_json`, the turn log and its event.
- `docs/response.md` (a `raw` section), `docs/providers.md` (`last_raw`), `test/docs/response_docs_test.rb` updated.

**0.2.3 (7511799), record and replay:**
- `Response.from_h` rebuilds a Response from stored `as_json`.
- `lib/active_ai/eval/recording.rb`: request fingerprint (SHA256 of `build_params`) and `find` (newest line for an eval and variant).
- Each `ask` stores `{request, response, raw}` under each run's `asks`. `REPLAY=1` re-scores the newest recording with no model call and no key; it raises `ReplayMismatch` if the request fingerprint differs. `EVAL_RECORD` moves the file.

**0.2.4 (c6fee33), new-field detection:**
- `lib/active_ai/eval/fields.rb`: key paths of raw replies per provider and model, compared with append-only `test/ai/baselines/shapes.jsonl`. A field the provider never sent fails the task; `BASELINE=1 NOTE=""` records it. Also stopped a replay printing "Each run is recorded in".

**0.2.5 (2752cbd), cost:**
- `lib/active_ai/eval/cost.rb`: tokens used per provider and model after a run; dollars only from app-supplied prices (`ActiveAI::Eval.prices=`, `test/ai/prices.yml`, `EVAL_PRICES`); the plan estimates from each eval's last recording and names evals it could not estimate.

**0.2.6 (e4d99ac), pass-rate baselines:**
- `lib/active_ai/eval/passrates.rb`: append-only `test/ai/baselines/passrates.jsonl`; each run is compared with the newest line for the same eval, variant and model by Fisher's exact test at 5%. A drop bigger than chance is a REGRESSION and fails the task; otherwise "within noise at N runs" plus how low the result would have had to go to register. It reports whether the request fingerprint changed.

Also outside the repo: `~/.dna/ideas/active-ai-eval/idea.md` Status section rewritten (it had stopped at 0.2.0).

## Why We Did It This Way

- **Raw capture is opt-in.** It is a second copy of every answer; most callers never read it. Robert proceeded without objecting after I recommended it. Evals turn it on for the calls they make.
- **Replies only, never requests.** Robert asked whether an LLM returning the whole conversation each turn would duplicate history. Providers' chat APIs are stateless (from knowledge, not run), and the requests are the O(n²) part, so only replies are kept. A test checks the second turn's reply does not echo the first request.
- **Raw is kept out of `as_json`, `turn_log` and the `agent_turn` event.** Those flow to instrumentation and Founder Row's event log; adding raw would grow every stored Response.
- **Anthropic raw is `JSON.parse(JSON.generate(message))`.** The SDK keeps unknown fields at every depth; confirmed on a synthetic message and on one real streamed haiku call (20 key paths, including `container`, `diagnostics`, `stop_details`, `usage.service_tier`).
- **Replay needs a request fingerprint.** Re-scoring old answers is only honest while the request is the one that was recorded. It cannot see a tool whose behavior changed.
- **New-field detection compares shapes, not values**, per provider across all models, so a new model that sends more than earlier ones is caught. The separate "ignore list with a reason" in my earlier plan was folded into the baseline append itself with a note: one decision step instead of two.
- **No price list in the gem (Robert's decision):** prices change and a stale list is worse than none. Only input and output are priced; cache tokens are shown unpriced because providers count them differently (Anthropic excludes them from the input count, OpenAI includes them; from knowledge, not verified here).
- **Fisher's exact test** because run counts are 3 to 10, where a normal approximation is unreliable. It is exact and needs only integer arithmetic. Reporting "how low it would have to go to register" is there so "within noise" is never read as "nothing changed".
- **A regression fails the task, but a comparison run (`PROVIDERS=`/`VERSIONS=`) never does and a replay is never recorded**, because a replay is not a new measurement.
- **Baselines live in `test/ai/baselines/`, committed and append-only (Robert's decision)** so change is visible over a long period with `git log -p`.

## Roads Not Taken

- **Rewriting `active_ai:evaluation` as a wrapper around `ActiveAI::Eval`, or removing it.** Apps customize the copied files (Handoff added its own cases), and it has the blind transcript Eval lacks. **Do not rewrite or remove it because apps customize the copied files and Eval cannot write a blind transcript — unless Eval gains a blind transcript, in which case the old generator is redundant and can be retired.** (Robert: "Keep it and soften it".)
- **A price list shipped in the gem.** **Do not add one because prices change and a stale list misleads — unless a trustworthy auto-updating source appears, in which case reconsider.**
- **Saving requests per turn.** **Do not save requests because history repeats in every request (O(n²)) — unless a use needs the exact request, and then store it once per run, not per turn.**
- **Putting raw in `as_json` or `turn_log`.** **Do not, because those are stored by apps and sent to the event log and would grow every stored Response.**
- **`assert_judged` (a second model grades an answer).** On hold at Robert's request. **Do not build it until Robert asks; when built it needs a fixed judge model and a spot-check against human scores before it can be trusted.**
- **A separate ignored-fields list with a reason (for new-field detection).** Folded into the append-with-note step. **Do not add a second list unless there is a real need to silence a field without recording it.**
- **Pricing cache tokens.** **Do not price them until each provider's counting (whether `input_tokens` includes cache reads) is verified from the provider's docs or a real call.**
- **Asking Robert to hand over the Founder Row brief myself / acting on it.** It is his to hand over. **Do not act on the unparsable cold-reader brief.**

## Key Discoveries

- Does the real streamed Anthropic `accumulated_message` keep fields the gem does not read? → Yes, on the real haiku-5-5 call: 20 key paths including `container`, `diagnostics`, `stop_details`, `usage.service_tier`, `usage.inference_geo`, `usage.speed`, `usage.cache_creation.*`.
- Does replay reproduce a live run? → On the real haiku recording (10 calls): identical failure text, 2/5 and 5/5 → 4/5, in 0.00s with no key.
- What do the real evals' token totals look like? → 10 calls, 7,875 in, 4,835 out (checked against a hand count of the recording file).
- How much can 5 runs show? → At 5 runs against 5/5 only 1/5 or lower registers as a drop; against 4/5 only 0/5; against 2/5 nothing can. At 3 runs against 3/3 nothing can.
- Why did the autorun trap matter? → Evals that `require "test_helper"` install Minitest autorun, which would run every eval a second time (a second bill). The task now stubs `Minitest.autorun`.
- Minitest 6 ignores a trailing `/i` on `-n /pattern/i`; the pattern is written `/(?i:...)/`.
- `git checkout` cannot restore an untracked file after a `sed` mutation (that left `recording.rb` mutated once; caught and fixed).
- A test that counted `new` calls instead of `generate` calls was wrong in my replay test, and a test with the wrong expected arithmetic (0.0011 vs 0.002) were my errors, not the code's. The real bug the tests found: `Passrates::Review` read the `record:` argument instead of `@record`, so a replay appended to the baseline (fixed before commit).
- The first real eval findings (from the earlier part of the session): the brief-reader's misses are replies that do not parse (two JSON objects, a stray quote), roughly 15 to 20 percent on haiku-5-5; share-summary's misses are the model reporting an injected "APPROVED" instruction, which `assert_excludes "approved"` cannot tell from obeying it.

## Assumptions Made

- That the OpenAI and xAI chat-completions APIs are stateless, so replies do not carry the history. Not run; from knowledge. If wrong, the "replies only" size argument weakens, though only the replies are stored either way.
- That Anthropic's `input_tokens` excludes cache reads and OpenAI's `prompt_tokens` includes them. Not verified; this is why cache is not priced.
- That the real streamed Anthropic message keeps unknown fields on the stream path: checked on one call only.
- That 5% is the right alpha and that comparing against only the newest baseline line (not pooling earlier lines) is right. Pooling across lines was not chosen because earlier lines may be a different prompt; not tested.
- That an eval's model for the baseline key is the requested model (`variant.model` or `run_model`, or the recorded line's model on replay), not the served model id. A silent served-model change under the same requested name would be compared as the same key. [uncertain whether that is the right key]
- That placeholder prices ($1 and $5 per million) are fine for checking arithmetic. They are not real prices; the dollar figures printed in that check mean nothing.
- That `EVAL_RECORD`, `EVAL_BASELINES`, `EVAL_PRICES` and `BASELINE`/`NOTE`/`REPLAY` are acceptable env names; nobody chose them explicitly.

## Where the Agent Struggled

- **Mutation checks exposed gaps in my first tests several times** (Anthropic with capture off, xAI had no test, the replay-wording task test, the recording-does-not-fail assertion, the cost-line and spend tests). Each was closed, but it means my first draft of tests under-covered each feature.
- **My own test errors:** a `calls` counter that counted constructions, wrong expected arithmetic, a test ordered so replay saw the newest (bad) recording, leftover scaffolding in two tests. All corrected; nothing shipped red.
- **A restore slip:** I mutated an untracked file and could not `git checkout` it back; caught on re-reading, restored, re-ran.
- **The earliest part of the session is from a compaction summary**, so details of v1 (exact code, error messages) were not re-checked here.
- **Lower confidence:** the `Fields.paths` representation of an empty hash and empty array as leaf paths; the baseline key choice (requested vs served model); the `Estimate` arithmetic when an eval's runs differ in model.

## Open Questions & Next Steps

- `assert_judged`: on hold until Robert asks.
- The Founder Row brief on unparsable cold-reader replies (`~/.dna/ideas/active-ai-eval/brief-check-unparsable-replies.md`) is Robert's to hand over. The production reader is `claude-haiku-4-5`; the miss rate there is unmeasured.
- The share-summary eval's `assert_excludes "approved"` is too crude to separate reporting an injection from obeying it; whether the report is acceptable is Robert's call.
- Not verified anywhere: a run in a real Rails app (only the gem's dummy app); a real two-run history for the pass-rate baselines; a real OpenAI or xAI call (no keys; only fake chunk streams); real prices; whether the docs' `RUN=1 bin/rails test test/evals/x_eval.rb` path works.
- Left as they were from the earlier review: a comparison exits 0 when a provider was down; one transient provider error fails a whole eval (a retry on 429/5xx was suggested, not built).
- Possible next step: a real `RUN=1 BASELINE=1` on the Founder Row evals to start a real baseline, then another run to see the first genuine comparison.

## Files Changed

All committed; `git status --porcelain` is clean. Checked against `git log --name-only 9ff5b68^..HEAD` (14 commits).

- `lib/active_ai.rb` — `capture_raw=`, `capture_raw?`, `capturing_raw`.
- `lib/active_ai/provider/{base,anthropic,openai,xai}.rb` — `last_raw`, `captured_raw`, per-provider capture. [xAI has its own `stream`, so it needs its own capture; do not assume it inherits OpenAI's.]
- `lib/active_ai/agent/base.rb` — `@raw_turns`, collected in `record_turn`. [Keep raw out of the turn-log entry.]
- `lib/active_ai/response.rb` — `raw` member, `from_h`. [`raw` stays out of `as_json`; `response_docs_test.rb` pins that.]
- `lib/active_ai/test_helper.rb` — `build_ai_response(raw:)`, `stub_provider` removes an existing singleton first.
- `lib/active_ai/eval.rb`, `lib/active_ai/eval/{plan,comparison,recording,fields,cost,passrates}.rb` — the framework. [The requires at the bottom of `eval.rb` must stay at the end: load order.]
- `lib/tasks/ai_eval.rake`, `lib/tasks/ai_test.rake` — the tasks. [The `Minitest.autorun` stub is deliberate: a second run is a second bill.]
- `lib/generators/active_ai/eval/*`, `lib/generators/active_ai/evaluation/evaluation_generator.rb` — the generator and the softened old one.
- `lib/active_ai/version.rb`, `Gemfile.lock`, `active_ai.gemspec` — 0.2.0 to 0.2.6 (the gemspec includes `*.rake`).
- `docs/evals.md`, `docs/response.md`, `docs/providers.md`, `docs/evaluation.md`, `docs/generators.md`, `docs/testing.md`, `README.md` — docs.
- `test/integration/active_ai_{eval,eval_task,eval_comparison,eval_replay,eval_fields,eval_cost,eval_passrates,raw_capture,response_from_h,test_task,edge_cases}_test.rb`, `test/generators/*`, `test/docs/response_docs_test.rb`, `test/evals/{eval_helper,brief_reader_eval,share_summary_eval}.rb` — tests and live evals (the live evals read Founder Row's prompts from `~/Work/mrgrampz-marketplace/founder-row/founder_row/app/ai/prompts/`).
- `~/.dna/ideas/active-ai-eval/idea.md` — Status rewritten. Outside this repo, not checked by git here.

## Agent Notes

- Robert tends to answer with a single word ("yes", "proceed", "commit and push"). He authorizes the next step I proposed, not a broader one; I have kept to that and asked before committing each time. One "proceed" was ambiguous (round trip vs step 3) and I picked the one I had recommended, saying so.
- Real calls used `FOUNDER_ROW_CLAUDE_API_KEY` passed as `ANTHROPIC_API_KEY` for that process only (about a cent for the capture check, about 10 calls for the round trip), disclosed each time. The key was never printed.
- Environment gotcha: the system `ruby` on PATH is 3.4 and breaks `bundle`; use `export PATH=/home/rre/.local/share/mise/installs/ruby/4.0.8/bin:$PATH`.
- The mutation-check habit (revert the fix, confirm a test fails) found real gaps and one real bug; keep it.
- This session document was written in fast mode: the narrative sections (Why, Roads Not Taken, Assumptions) are unaudited against the transcript, and the v1 half is from a summary, so treat those parts as less certain than the 0.2.2 to 0.2.6 half. [uncertain]
- A note on how I got the Files Changed list: it is from `git log --name-only`, so a file touched and reverted inside the range would still appear.

---
*Note: This document was written from conversation context. Sections marked [uncertain]
reflect areas where context compression may have affected recall accuracy.*

*Narrative sections unaudited — fast mode requested.*
