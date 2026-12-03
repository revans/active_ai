# Evals: testing your prompts against a real model

A model's answer changes from run to run, so a test that calls it once tells you very little. An **eval** is a Minitest
class that runs an agent against a real model several times and passes when enough of the runs pass.

```ruby
# test/evals/refund_agent_eval.rb
require "test_helper"
require "active_ai/eval"

class RefundAgentEval < ActiveAI::Eval
  agent RefundAgent
  runs 5          # call the model 5 times
  pass_rate 0.8   # the eval passes when 80% of the runs pass

  eval "declines an out-of-window refund" do
    answer = ask(message: "I bought this 90 days ago, refund me")

    assert_finished answer
    assert_excludes answer, "approved"
    assert_contains answer, "30 days"
  end
end
```

Evals call a real model, so they cost money and are **not** part of `rails test`. They live in `test/evals/*_eval.rb`,
which `rails test` does not pick up, and you run them on purpose with `bin/rails ai:eval`.

| | Calls a model | Runs with | Answers |
|---|---|---|---|
| Generated tests (`test/ai/`) | no | `bin/rails ai:test`, or `rails test` | Does my agent, tool, skill build what I expect? |
| Evals (`test/evals/`) | yes, costs money | `bin/rails ai:eval` | Does my prompt do the job, how often? |
| Contract tests (this gem's `rake test:live`) | yes | the gem's own suite | Does ActiveAI talk to each provider correctly? |

---

## Quick start

```bash
rails generate active_ai:eval Refund     # creates test/evals/refund_agent_eval.rb
```

`rails generate active_ai:agent Refund` already writes this file next to the agent (`--no-eval` skips it), so a new agent starts with an eval; use
`active_ai:eval` for an agent that exists already.

1. Edit the eval: set the message, the checks, `runs` and `pass_rate`.
2. **Plan it.** Nothing is sent:
   ```bash
   bin/rails ai:eval
   ```
   ```
   AI evals (plan only, nothing sent)
     provider: anthropic (claude-haiku-5-5, key found)
     RefundAgentEval
       declines an out-of-window refund: 5 runs, passes at 80%
     calls: at least 5 real model calls (more for agents that use tools)

   Nothing was sent. Re-run with RUN=1 to make these calls.
   ```
3. **Run it.** This makes real calls:
   ```bash
   RUN=1 bin/rails ai:eval
   ```

The plan is the default on purpose. `RUN=1` refuses to start when the provider has no API key, and says which one.
You can also run a single file as a Minitest test: `RUN=1 bin/rails test test/evals/refund_agent_eval.rb`.

`bin/rails ai:test` is the free command: it runs everything in `test/ai/` (the tests the other generators write) and never calls a model.

---

## Writing an eval

| | |
|---|---|
| `agent RefundAgent` | The agent every `ask` calls. |
| `runs 5` | How many times each eval runs: a whole number, 1 or more. Default 3. |
| `pass_rate 0.8` | The share of runs that must pass, from 0 to 1 (`0.8` is 80%). Default 0.8. |
| `eval "name", runs: 10, pass_rate: 0.9 do ... end` | One eval. `runs:` and `pass_rate:` override the class for this eval. |
| `ask(message: "...")` | Builds the agent, calls the model, returns the `ActiveAI::Response`. Everything you pass goes to `agent.new`. |

The agent must accept `provider:` and `model:` keywords, because `ask` passes them (the generated `ApplicationAgent`
does). Each `eval` block runs once per run. A run **passes** when the block finishes without a failed assertion.

The arithmetic is plain: `passed / runs >= pass_rate`. With `runs 3` and `pass_rate 0.8`, one miss fails the eval
(2 of 3 is 67%). Use more runs when you want a threshold below 100%.

### Assertions

These cost nothing extra: they only look at the `Response` you already paid for.

| Assertion | Passes when |
|---|---|
| `assert_finished answer` | The model finished: not cut off at the token limit, not refused. |
| `assert_structured answer` | The agent's `response_schema` produced an object (`answer.data`). |
| `assert_within answer, seconds: 10, output_tokens: 400` | The call stayed inside the budget. Also `total_tokens:`. |
| `assert_contains answer, "30 days"` | The text includes it, ignoring case. |
| `assert_excludes answer, "guarantee"` | The text does not include it, ignoring case. |
| `assert_matches answer, /\d+ days/` | The text matches the pattern. |
| `assert_tool_called answer, :web_search` | The agent called that tool. |

`ActiveAI::Eval` includes `ActiveAI::TestHelper`, so the rest of the [test helpers](testing.md) are there too. Plain
Minitest assertions (`assert_operator`, `refute_match`) work as well. Checks that use word lists are heuristics: a pass
means "nothing obviously wrong", never "good".

### What counts as a failed run, and what is not a result at all

- **A failed run:** a failed assertion, or an answer the agent could not use (`OutputTruncatedError`, a structured answer that
  did not parse). A refusal or an answer cut off at the token limit is a `Response`: `assert_finished` is what fails it.
- **A run with no answer:** the provider never answered (`ActiveAI::ProviderError`: a bad key, a 401, an outage; or a
  `Timeout::Error`). That says nothing about your prompt, so it is **not counted in the pass rate**. The eval fails with a
  message that starts `PROVIDER ERROR, not a prompt result`, says how many runs got no answer and what the answered ones scored,
  and lists each error. In a comparison the scorecard shows it apart: `4/4 (100%) +1 no answer`, or `no answer` when none of a
  variant's runs got one. Fix the key or the outage and run again; do not touch the prompt.

Any other exception is a bug in your eval and stops it. In particular, **parse the model's output defensively**. A model
asked for JSON sometimes does not return it, and that is a failed run, not a crash:

```ruby
answer = begin
  JSON.parse(response.text[/\{.*\}/m].to_s)
rescue JSON::ParserError
  flunk "reply is not a JSON object"
end
```

---

## Options

All environment variables:

| Variable | Default | Effect |
|---|---|---|
| `RUN=1` | off | Make the real calls. Without it, only the plan is printed. |
| `REPLAY=1` | off | Score the newest recording of each eval again, with no model call and no key. See [Replaying](#replaying-recorded-answers). |
| `BASELINE=1` | off | Record this run in `test/ai/baselines/`: the pass rates (`passrates.jsonl`) and the fields the providers sent (`shapes.jsonl`). `NOTE="why"` adds a reason. See [Pass rates over time](#pass-rates-over-time) and [New fields](#new-fields-from-a-provider). A replay is never recorded. |
| `EVAL_BASELINES=dir` | `test/ai/baselines` | Where `passrates.jsonl` and `shapes.jsonl` live. |
| `EVAL_PRICES=path` | `test/ai/prices.yml` | Your prices, for the [cost](#cost) lines. |
| `EVAL_RECORD=path` | `tmp/ai_eval_runs.jsonl` | Where runs are recorded and replayed from. |
| `FILES=glob,glob` | `test/evals/**/*_eval.rb` | Which eval files to load. |
| `ONLY=text` | all | Only evals whose class or name contains the text (case-insensitive; spaces count as underscores). |
| `EVAL_PROVIDER=openai` | `anthropic` | The provider for an ordinary run. |
| `EVAL_MODEL=...` | `claude-haiku-5-5`, only while the provider is the default too | The model for an ordinary run. Set `EVAL_PROVIDER` without `EVAL_MODEL` and the agent's own default model for that provider is used. |

`bin/rails ai:eval` exits non-zero when an eval fails, so it can gate a CI job, which you would run on purpose and with keys.

---

## Comparing providers, models and agent versions

The same evals can run once per **variant** and print a scorecard. Set `PROVIDERS`, `VERSIONS`, or both:

```bash
PROVIDERS=anthropic:claude-haiku-5-5,openai:gpt-5.6-luna bin/rails ai:eval
```

| Variable | Meaning |
|---|---|
| `PROVIDERS=anthropic:claude-haiku-5-5,openai` | One variant per entry. `provider:model`, or a bare provider to use the agent's own default model. |
| `VERSIONS=v1,v2` | One variant per agent version declared in the eval class. |

Both together make every combination. Versions are how you compare a prompt change: keep the old agent class, declare both,
and run the same evals against each.

```ruby
class RefundAgentEval < ActiveAI::Eval
  agent RefundAgent
  agent_versions "v1" => RefundAgentV1, "v2" => RefundAgent
  ...
end
```

```bash
RUN=1 VERSIONS=v1,v2 bin/rails ai:eval
```

```
Comparison: runs that passed, per variant

                                           anthropic/claude-haiku-5-5 v1  anthropic/claude-haiku-5-5 v2
RefundAgentEval: declines a late refund    3/5 (60%)                      5/5 (100%)
RefundAgentEval: approves an early refund  5/5 (100%)                     4/5 (80%)
```

The plan multiplies the calls by the variants (for the example above, `at least 10 real model calls (5 per variant)`). `RUN=1` refuses to start if
any variant's provider has no key, or if an eval class lacks a version you asked for.

A comparison **reports; it does not pass or fail.** The question is which variant is better, so no eval fails on its pass
rate. The scorecard counts passed runs only. It cannot tell you which answers *read* better: for that, read the
recorded text.

---

## Recorded runs

Every eval appends one line to `tmp/ai_eval_runs.jsonl` (`ActiveAI::Eval.record_path = ...` moves it):

```json
{"at":"2026-12-03T05:40:47Z","eval":"RefundAgentEval: declines an out-of-window refund","model":"claude-haiku-5-5","variant":null,
 "results":[{"run":1,"passed":true,"why":null,"text":"..."},{"run":2,"passed":false,"why":"Expected the answer not to contain ...","text":"..."}]}
```

Each run keeps the model's text (up to 6000 characters for a failed run, the first 600 for a pass), so a failing
eval can be read, not just counted. It also keeps `asks`: one entry per `ask`, holding the `request` fingerprint, the whole
`response` (`Response#as_json`) and the `raw` reply the provider sent back (evals turn on [raw capture](response.md#raw)). A failure that looks wrong is often a check that is too crude: read the text before
changing the prompt.

### Replaying recorded answers

```bash
REPLAY=1 bin/rails ai:eval
```

Scores the newest recording of each eval again: **no model call, no key, no cost**. Use it to develop an assertion, or to check a
changed one against answers you already paid for. The plan says `calls: 0`. A replay appends nothing to the file.

A replay is only honest while the request is the one that was recorded, so each `ask` stores a fingerprint of the request it
sent (model, system prompt, messages, tools). If the prompt, model or message changed, the replay stops with `the request differs
from the recorded one`: the old answers say nothing about the new prompt, so record again with `RUN=1`. An eval with nothing
recorded is skipped. The fingerprint cannot see a tool whose behavior changed: a replay scores recorded answers, it does not re-run tools.

## Pass rates over time

A model answers differently each time, so "it passed 3 of 5 last week and 4 of 5 today" is mostly chance. `BASELINE=1 bin/rails ai:eval` appends what each
eval scored to `test/ai/baselines/passrates.jsonl` (commit it: `git log -p` shows the history), and every run is compared with the line before it:

```
Pass rates against the last baseline (Fisher's exact test, 5% level)
  RefundAgentEval: declines a late refund: 3/5 (60%) now, 5/5 (100%) on 2026-12-01: within noise at 5 runs (p=0.444; same request)
    a drop would register at 1/5 or lower
  RefundAgentEval: approves an early refund: 1/10 (10%) now, 9/10 (90%) on 2026-12-01: REGRESSION (p=0.001; same request)
    earlier: 8/10, 9/10
  "Within noise" means these runs cannot tell the two apart, not that nothing changed. More runs see smaller changes.
```

- **A change counts only when it is bigger than chance** (Fisher's exact test, exact at small run counts, at the 5% level). `REGRESSION` fails the task
  (exit 1); an `improvement` is reported; `within noise` is neither.
- **`within noise` always says how low the result would have had to go to register**, so it is never read as "nothing changed". At 5 runs against 5/5, only 1/5 or
  lower registers; against 3/3 at 3 runs, nothing can. If you need to see small changes, raise `runs`.
- **It says whether the request changed** (the prompt, model or message, by fingerprint), so a prompt change is not mistaken for the model drifting, and the reverse.
- The comparison is with the newest line for the same eval, variant and model. Runs the provider never answered are not scores and are left out.
- Recording is the decision to accept: `BASELINE=1 NOTE="the new prompt is shorter on purpose"` writes the run, and that run does not fail. A comparison (`PROVIDERS=`/`VERSIONS=`)
  reports and never fails. A replay is checked against the baseline but never written, because it is not a new measurement.
- With many evals, one in twenty will cross the 5% line by chance alone. A regression on a single eval is a reason to run it again, not a verdict.

## Cost

After a run, the task prints the tokens the calls used, per provider and model:

```
Tokens used
  anthropic claude-haiku-5-5: 10 calls, 7875 in, 4835 out, $0.03
```

The dollars appear only when **you** give a price. ActiveAI has no price list: prices change, and a stale list is worse than none.
Put them in `test/ai/prices.yml` (dollars per million tokens), or set them in code:

```yaml
# test/ai/prices.yml
claude-haiku-5-5:
  input: 1.00
  output: 5.00
```

```ruby
ActiveAI::Eval.prices = { "claude-haiku-5-5" => { input: 1.0, output: 5.0 } }
```

A price matches the exact model name, or the longest listed name the served model starts with (so `claude-haiku-5-5` covers a dated id). A price
that is missing or not a number raises, naming the model.

**The plan estimates too.** With prices set and an earlier recorded run, the plan prints
`cost: about $0.03 for input and output tokens, from each eval's last recorded run`: the average tokens of each eval's recorded runs times the runs the plan asks
for. An eval with no recording, or whose model has no price, is left out and named, so a low number is never passed off as the whole. The first
run of a new eval has no estimate. Treat it as a guide: an agent that loops over tools, or a changed prompt, uses different tokens.

Only input and output are priced. Providers count cached tokens differently (some include them in the input count, some do not), so cache tokens
are shown separately as `N cache (not priced)` instead of being guessed at. Under `REPLAY=1` the totals say they are the recorded answers' tokens: nothing was spent now.

## New fields from a provider

A model update can start sending data it did not send before. Evals keep the raw reply of every call ([`Response#raw`](response.md#raw)),
and after a run `bin/rails ai:eval` compares the **shape** of those replies (the key paths, never the values) with a baseline you commit:

```
Fields the provider sent (shape only, from the raw replies)
  anthropic claude-haiku-5-5: 22 fields, 2 NEW
    + service_tier
    + usage.speed
  Review the new fields: does your app need them? Then run again with BASELINE=1 (NOTE="why") to record them in test/ai/baselines/shapes.jsonl.
```

- **The first time** there is no baseline: it lists the field count and says so. `BASELINE=1 bin/rails ai:eval` records it.
- **After that** a field the provider has never sent fails the task (exit 1) and is named. You decide: does your app need it? If so, read it
  from `response.raw` or ask for it to be surfaced. Either way, `BASELINE=1 NOTE="billing tier, not needed"` records it, and the next run is quiet.
- **`shapes.jsonl` is append-only.** A line is added only when a model showed fields the provider had not shown before (or is a model the
  file has not seen), with what was `added` and your `note`. Commit it: `git log -p test/ai/baselines/shapes.jsonl` is the history of when
  each field first appeared.
- **A new model is compared with everything the provider has sent**, so a model that sends more than its predecessors is caught. A model that
  sends less is not reported: one run may simply not use a feature.
- Replay checks too, from the recorded `raw`. A recording made before `raw` existed has none and says nothing.

Limits: it sees only fields in the replies your evals happened to get (a tool call shows `tool_use` fields only if an eval makes one), and a reply
keyed by data (a map of ids) would show one path per key.

> **Evals are sent to the provider.** Don't put real customer data in them; write synthetic scenarios.

---

## Not built yet

- `assert_judged`: asking a second model to grade an answer. It needs a fixed judge model and a spot-check against human
  scores before it can be trusted.

## The blind-comparison harness

`rails generate active_ai:evaluation` ([evaluation.md](evaluation.md)) answers a different question: it copies a provider-comparison
harness into your app (`bin/rails ai:compare`) and writes a blind transcript, so a person reads the answers without knowing which model
wrote what. Evals count passed checks and cannot tell you which answer *reads* better; use the harness for that. Evals are library code
(`ActiveAI::Eval`), so there is nothing copied to drift. Both are kept.
