# Workflow fan-out caps and model pins

Every fan-out in the saved multi-agent workflows has a count cap in code and a named model. Since 2026-12-20 these workflows run on T3 from `chezmoi/dot_t3/workflows/dotfiles/*.mjs` ([[architecture/dotfiles-t3-workflows]]); before that they were `claude/workflows/*.js`.
A schema `maxItems` or a prompt limit is not a cap, because the runtime or the agent can ignore it.
The caps matter more on T3: each agent step is a full Claude thread, and T3 has no token budget. The runtime stops a run at 1000 agents, or at the `maxAgents` value of the payload. That limit is a last guard, not a replacement for a cap on each fan-out.

## Why

On 2026-10-15 a move-my-cheese run started 46 opus verify agents.
The source was its brie-ground child, not move-my-cheese.
`verifyEvidence` in `brie-ground.js` started one refute agent for each decision-critical claim.
It had no count cap and no `model`, so each agent used the parent model (opus).
A deep sub-question can extract 12 sources × 4 claims, so 46 agents was a normal result.

## Rules

- An `agent()` call with no `model` and no `agentType` runs on opus. A call with only an `agentType` gets the model and effort of that role from `ROLE_DEFAULTS` in `runtime.mjs`. Set `model` or `agentType` on each fan-out worker.
- Cap each fan-out whose item count comes from agent output. Use a `slice`, a `LIMITS` value, or a check that blocks the run.
- Remove repeats before the fan-out, not after it. A repeat shares the verdict of the first copy only when the verifier read the same thing: brie-ground keys on claim and citation.
- Know a child workflow's worst case. brie-ground's worst case is 35 agents. On Claude, callers reserved that budget with `BRIE_GROUND_MAX_AGENTS = 35`. T3 has no token budget, so the T3 port dropped the reservation.
- Log the number of items that the cap drops. Report capped items as unverified, not as checked.
- Batch items into one agent when each item needs only a short check. Each agent start costs its startup context, so one agent per item multiplies that cost.

## Current caps (2026-10-16)

A row marked with an open PR describes the code on that PR branch. A stacked PR is pending its base PR.
PR #1830 retired sliced-bread-audit and cheese-factory, so the table has no row for them.

| Workflow | Fan-out | Cap | Model |
|---|---|---|---|
| brie-ground | sub-questions | 5, at most 3 deep; extra deep ones run shallow; the rest go to `open_questions` | — |
| brie-ground | verify | one batched agent per sub-question; 4 distinct claim and citation pairs; code matches verdict ids | explorer, sonnet |
| brie-ground | deep search | one agent for all angles; angles 3 to 6, 6 results per angle, repeat URLs removed | sonnet |
| brie-ground | deep extract | 12 URLs in batches of 4, so 3 agents; 4 claims per source | sonnet |
| triage-sweep | gather | one agent and one redo, then `blocked` | explorer, haiku; `runner` in PR #1359 |
| triage-sweep | ground | one agent per batch of 4 items of one kind; one redo for missing items | explorer |
| triage-sweep | verify | one agent per batch of 4 closing items | explorer |
| triage-sweep | map | one agent per lens; 60 open items per lens | explorer |
| triage-sweep | route | single call | opus; `explorer` type, `formatter` in PR #1359 |
| age-fanout | dimension reviewers | 12 distinct dimensions, else blocked | opus |
| age-fanout (PR #1357) | assignment reviewers | 5 `age-route` assignments; the rest are logged and returned | opus |
| hill-climb-threads | adopt, climb, verify, publish | 8 threads × 12 rounds | sonnet |
| move-my-cheese | criterion judges | 24 criteria per plan, else rejected; one judge runs a batch of checks | sonnet |

### brie-ground (PR #1340, merged)

The worst case is 35 agents: recall 2, plan 2, 3 deep sub-questions × 7, 2 shallow sub-questions × 3, synthesis 2, and prototype 2.
A deep sub-question uses wiki, search, 3 extract batches, code, and verify.
The worst case was 96 agents before this PR.

A claim past the verify cap, or a claim with no verdict, is `unchecked`.
Code ignores an unknown or repeated verdict id.
An unchecked decision-critical claim stops the recall short-circuit, so the run does fresh research.
A sub-question with no evidence goes to `failed_sub_questions` and `open_questions`.
A dropped sub-question goes to `open_questions`.
Code lowers `certain` to `speculating` when a sub-question is ungrounded or a decision-critical claim is not verified.
The result reports `dropped_sub_questions` and `unchecked_claims`.

### Prelude reservation (retired 2026-12-20)

The workflow prelude `claude/workflow-prelude/prelude.js` reserved `BRIE_GROUND_MAX_AGENTS` of the Claude token budget for each brie-ground child. T3 has no token budget, so the T3 port dropped the reservation and folded the prelude into move-my-cheese.

### triage-sweep (PR #1337, merged)

At `limit` 200, the worst case is 302 agents, not about 800; a test checks the count.
`limit` defaults to 30 and has a maximum of 200 per kind.
A 50k token floor ran before the first agent, before Map, and before Route, until the T3 port removed token budgets. The `maxAgents` limit now bounds a run.
Code moves each unconfirmed close to needs-human, so the close rule does not depend on the prompt.
PR #1359 sets Gather to the `runner` type and Route to the `formatter` type. It is stacked on PR #1358, which adds those agent types, so it is pending its base.

### age-fanout (PR #1357, open)

The packet agent plans the review with `age.pyz age-route` and takes the review lock.
Review starts one reviewer per planned assignment and caps the wave at 5.
Code logs the dropped assignments, and Reconcile records them as coverage restrictions.
`AGE_FANOUT_MAX_AGENTS` drops to 14.
Until the PR merges, main starts one reviewer per dimension, up to 12.

### Judge batching

PR #1358 (open) lets `judge` verify mode take a list of checks and return one verdict per check id.
move-my-cheese already runs one judge per batch of checks.

## Tests

Each cap has an offline test in `tests/workflows/`. The test fails on the code from before the cap.
