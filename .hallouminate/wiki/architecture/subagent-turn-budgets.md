# Sub-agent turn budgets: the data behind the `maxTurns` caps

Every rendered Claude sub-agent carries a `maxTurns` cap (shipped in PR #344) so a
runaway agent hands its partial digest back to the coordinator at the cap instead
of burning unbounded agentic turns — the motivation is API-credit cost, not
quality. The caps are harness-enforced (mechanical) rather than prompt-level "be
frugal" instructions, which drift. This page records the measured turn and
context distributions the caps were grounded in, so the values can be revisited
when legitimate work gets clipped rather than re-derived from scratch.

**Update (PRs #392/#401/#407):** `maxTurns` frontmatter turned out to be
unenforced upstream (claude-code#41143 — the hardcoded default always wins), so
enforcement moved to the `turn-budget-guard` hook. The data below still grounds
the budget values; the hook's non-obvious mechanics are at the bottom of this
page.

## Compaction replaces turn caps (2026-10-20)

Sub-agents now compact instead of stopping. There is no turn limit on any
harness. The historical data below explains the old caps.

- **Claude agents:** every `agents/registry.yaml` agent renders
  `autoCompactWindow` (Claude Code v2.1.296+, range 100000 to 1000000).
  The window was 120000 in PR #1414 and rose to 150000 on 2026-10-21, so
  compaction fired near 125K. On 2026-12-11 the sonnet and opus agents and
  the three built-in shadows moved to 175000, so compaction fires near 150K,
  the API's default compaction trigger.[^compaction-default] The 120K "dumb
  zone" came from Claude 4.x benchmarks; Claude Opus 5.5 and Claude Sonnet
  5.5 have a 1M window and one price at every prompt length.[^model-5-5]
  The value is not yet measured on them. The haiku agents keep 150000; this
  re-tune leaves them unchanged. Claude Haiku 5.5 bills prompts over 100K
  tokens at a higher rate,[^haiku-pricing] and 150000 already compacts above
  100K, so the window does not keep haiku prompts on the lower rate. OMP and
  Codex still use 150000.
  `maxTurns` is gone from the registry, both renderers, and OpenCode `steps`.
- **Built-in shadows:** `claude/agents/{Explore,Plan,general-purpose}.md` are
  user agents with the built-ins' names, so they override the built-ins. A
  live headless run confirmed it: the Explore tool list lacked Grep, Glob, and
  Skill, which only the shadow removes. `workflow-subagent` and the `claude`
  catch-all are not shadowed, because their runtime prompts are unknown.
- **The window triggers early.** With `autoCompactWindow: 120000`, a Haiku 5.5
  Explore compacted at `preTokens` 95,832, 92,125, and 89,543, and its context
  peaked at 87,599. Claude Code reserves about 25K below the window. To
  compact near 120K, set about 145000. That is why the window is 150000.
- **Control:** the built-in Explore ran the same task with no compaction. It
  peaked at 190,046 tokens, and the old guard stopped it.
- **Guard:** `turn-budget-guard` has no turn ceiling. An agent whose definition
  (`<cwd>/.claude/agents/<type>.md` or `~/.claude/agents/<type>.md`) sets
  `autoCompactWindow` is exempt, with log reason `auto-compact`. Every other
  type keeps the 150k/180k context ceiling: `workflow-subagent`, `claude`,
  plugin agents such as `milknado:milknado-worker`, and project-local agents
  without the field.
- **Role bodies carry no token stop line (2026-12-22).** `explorer`,
  `generalist`, `researcher`, `ghostbuster`, and `nih-scanner` still told the
  agent to stop near 120K, so it stopped before compaction could fire. Those
  lines are gone, and `tests/phase-agent-handoff.bats` rejects a new one with
  any two- or three-digit thousands count, in either case. The
  tool-call budgets in `ghostbuster` and `nih-scanner` stay.
- **Other harnesses:** OMP sets `task.agentCompactionThresholdOverrides` to
  150000 per agent. Codex sets a global `model_auto_compact_token_limit` of
  150000, which also covers the main session.
- **No per-model exceptions:** the user considered keeping Fable (Claude) and
  Astra (Codex) on their defaults, then chose 150000 for every model (since
  2026-12-11, 175000 for Claude sonnet and opus agents; see above). Claude
  can exclude a model through `modelSettings.<model>.autoCompactWindow: "auto"`
  in `settings.json`, but agent frontmatter acts as a ceiling over it. Codex
  can exclude a model only through a static `model_catalog_json`, which turns
  off remote model discovery. Pi and OpenCode have no
  per-agent compaction key. OpenCode sub-agents lost their `steps` cap and
  compact only at the global trigger.
- **Gotcha:** `dots sync` deploys `DOTFILES_DIR`, which defaults to
  `~/Dev/dotfiles`. A worktree deploy (`DOTFILES_DIR=$PWD dots sync`) lasts
  only until another session syncs main. One such sync reverted a live test
  midway on 2026-10-20.
- **Evidence:** the research report
  `~/.local/share/cheese/briesearch/research/context-dumb-zone-compact-window/context-dumb-zone-compact-window.md`
  records the long-context benchmarks behind the 120K choice.

See [[agents-dir]] for the registry and [[agent-vs-skill-tiering]] for why each agent gets its own context window.

## How the data was measured

Pulled via the `session-analytics` skill (DuckDB, historically at
`~/.claude/analytics/sessions.duckdb`), claude harness, all projects. All figures
are aggregate counts and percentiles — no session IDs, project names, paths, or
content. Reproduce with the queries in that skill against `raw_entries`.

- **Sub-agent invocation** = one sidechain chain. `raw_entries.isSidechain=true`
  rows grouped into chains via `parentUuid`; every one of the 732 observed chains
  had a null-parent root, so chains are self-contained invocation units.
- **Turn** = one assistant inference (one `type='assistant'` message in the chain).
- **Agent type per chain** = ASOF-matched to the nearest preceding `agent_spawns`
  row in the same session (~67% matched; 241 chains were unmatched and skew
  lighter — treat per-type rows as the matched subset).
- **Context occupancy at a message** = `input_tokens + cache_read_input_tokens +
  cache_creation_input_tokens` from `message.usage`.
- **Dumb zone** = context ≥ 120K tokens.
- **Sample**: 732 sub-agent invocations across 158 sessions; the orchestrator
  contrast is 389 main (non-sidechain) sessions.

## Turns per invocation, by agent type

Well-sampled agents (n ≥ 6). `peak` columns are the per-chain peak context;
`crossed` is how many chains entered the 120K dumb zone.

| Agent | n | p50 | p90 | p95 | max | med peak | p95 peak | crossed 120K |
|---|---|---|---|---|---|---|---|---|
| coder | 74 | 55 | 157 | 183 | 244 | 100K | 177K | 20/74 |
| general-purpose | 165 | 26 | 101 | 123 | 339 | 74K | 146K | 20/164 |
| Explore (built-in) | 26 | 47 | 78 | 97 | 143 | 86K | 116K | 0 |
| reviewer | 84 | 27 | 48 | 54 | 81 | 80K | 129K | 8/85 |
| researcher | 50 | 27 | 41 | 46 | 81 | 64K | 92K | 0 |
| explorer | 57 | 16 | 36 | 51 | 65 | 55K | 99K | 0 |
| whey-drainer | 8 | 7 | 15 | 18 | 21 | 20K | 62K | 0 |
| duckdb-expert | 6 | 13 | 23 | 23 | 23 | 30K | 36K | 0 |

Scanners are too thin to percentile (n ≤ 3 each): `ghostbuster`, `nih-scanner`,
`roquefort-wrecker`, plus the since-removed (2026-07) `ricotta-reducer`,
`fromage-age-arch`, `fromage-secaudit` — observed max turns 50–94.

Across all 732 invocations: mean 34 turns, p50 23, p95 108, p99 181, max 339.

## The dumb zone is an orchestrator problem, not a sub-agent one

- **Sub-agents rarely reach it.** Only 7% (51/731) ever cross 120K; when they do,
  the median crossing turn is 48 (mean 56). The median chain peaks at just 66K.
  Only `coder`, `general-purpose`, and `reviewer` produce any crossers.
- **Orchestrator sessions usually do.** 55% (214/389) cross 120K, median crossing
  turn 63, and the **median main session peaks at 125K** (p95 261K, max 436K),
  running a median of 83 turns.

The reframe that follows: a sub-agent `maxTurns` cap is a **credit-burn / runaway
backstop**, not a context-quality lever — 93% of sub-agents never approach the
dumb zone. Quality-at-large-context is the orchestrator's problem (taste-test gate
→ re-dispatch), not something a sub-agent turn cap fixes.

## Shipped caps (PR #344) and the gap to the data

`coder: 100`; all 14 other rendered agents: `50`. Claude honors the `maxTurns`
frontmatter emitted by `claude_agent_frontmatter()`. Codex renders its own agent files.

These are a deliberate **flat, conservative tightening**, not the raw p95s — for
several agents the cap sits *below* the measured p95 (e.g. `coder` p95 183 vs cap
100; `reviewer` p95 54 vs cap 50). The cap clips the runaway tail by design: a
capped agent returns its partial digest and the coordinator re-dispatches. If a
cap starts truncating legitimate work, this table is the evidence to raise it —
set the cap above the agent's real p95, below its runaway max.

## Built-in agents are out of reach

`general-purpose`, `Explore`, and `Plan` are Claude Code **built-ins**, not
rendered by `agents/registry.yaml`, so they cannot carry `maxTurns`. This matters
because they include the heaviest-tailed agents measured (`general-purpose` p95
123 / max 339; `Explore` max 143).

A same-name `~/.claude/agents/<name>.md` shadow is **not** a supported cap path:
the docs' file-scope precedence table (managed → CLI → project → user → plugin)
excludes built-ins, which are "always registered"; the `SubagentStart` matcher
treats built-in names and custom `name`-frontmatter as separate categories; and
for `general-purpose` (the default for untyped spawns) a shadow would replace
Claude's internal prompt fleet-wide. The only documented lever on a built-in is
`permissions.deny` (e.g. `Task(Explore)`, `Task(general-purpose)`) — which
*removes* it, not caps it — or `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS=1`
(headless/SDK only, removes all). Source: code.claude.com/docs/en/sub-agents
§Built-in subagents and §Choose the subagent scope.

## Enforcement layer: the turn-budget-guard hook (PRs #392, #401, #407)

`agents/hooks/turn-budget-guard.sh` → `agents/lib/turn-budget-guard.js` caps each
sub-agent on a dual ceiling — tool-call turns AND context **tokens** (real
`message.usage` from the transcript, not a byte proxy; PR #484), whichever trips
first — via PreToolUse hard-deny, a one-time PostToolUse wrap-up nudge, and
SubagentStop cleanup. Keyed on `agent_id` (hook events inside a sub-agent carry
it; orchestrator calls don't, so the guard no-ops on them). Fail-open on every
error path — the guard caps runaways, it must never become a denial-of-service.

Non-obvious facts a future agent would re-derive (learned in PRs #407, #484):

- **Context ceilings are 150k soft / 180k hard (2026-09-24).** They were 110k / 130k.
  Session analytics over 48 hours showed that coders stop on context, not turns.
  All 4 denied coders crossed 130k at 31–59 tool calls, far below the 100-turn cap.
  The median coder peaked at 108k. About 40% of growth was tool results, mostly
  batched whole-file `tilth_read` calls (the largest returned 50k characters).
  About 45% was retained thinking and output. The coder body now requires section
  reads: dispatch sites and the `needs-context` brief use `path#start-end`. The preamble
  and every tilth-reading agent omit the `tilth_read` `mode`, because the default
  picks full or outline by size; `mode: full` is only for a question a section cannot answer. The parent also re-dispatches
  fresh coders until the phase is done. It stops when a coder completes no new
  edit. This replaces the old "one fresh retry" cap, which stranded long work.
  `/cheese-factory` implements the stop with a commit-SHA stall guard (ADR-011 in
  [[adr/cheese-factory-workflow]]). A cook that runs low commits, advances
  `curd/<slug>`, and returns its checkpoint SHA. A repeated SHA stops the curd as
  stalled, and `LIMITS.continuations = 3` bounds the rounds. The checkpoint
  coordinator and its `worktree_fingerprint` no longer exist.

- **Context is real tokens; each hard ceiling reserves one checkpoint write (#552).**
  The signal remains the last assistant `message.usage` sum (`input +
  cache_creation + cache_read`), not transcript bytes. Once either the turn or
  context hard ceiling is exceeded, arbitrary tool calls are denied, but exactly
  one `mcp__tilth__tilth_write` call with one edit target beneath a `.cheese/` or
  `.context/` path segment may persist resumable state. The guard atomically
  creates `checkpoint-spent` before allowing the call, so concurrent attempts
  have one winner and a failed tool execution still consumes the allowance.[^checkpoint-write]
  The edit must use only content-writing ops (`CHECKPOINT_OPS` in the guard:
  `create_file`, `replace_text`, `prepend`, `append`, `replace`, `insert_*`,
  `replace_block`, `insert_after_block`); `delete*` and `move_file` stay denied.
  **Gotcha (#894):** the original set omitted `create_file` and `replace_text`, so
  a new `.cheese/notes/*.md` handoff was denied and 60 of 61 checkpoint artifacts
  were lost in one week. Keep the op list in one constant and name it in the deny
  message, so a future mismatch is self-correcting for the agent.[^checkpoint-ops]
  The decision log (2026-08-29 → 09-06) shows every hard-ceiling record with
  `ctx_source=tokens` and zero `bytes-fallback`, so the byte→token switch does not
  explain the rise in ceiling hits over [[operations/subagent-dispatch-analytics]];
  the coder context ceiling is the real trip (68 coder agents vs 15 turn-wall agents).
  Fresh and resumed agents use the same rule; the old three-call resume grace and
  its eligibility markers were removed after retained decision logs showed zero
  grace grants while fresh mid-run crossings accounted for every observed hard
  denial.[^checkpoint-evidence]
- **State is append-only on purpose.** Parallel tool calls in one batch fire
  concurrent PreToolUse hooks; the original state.json read-modify-write lost
  increments (duplicate turn counts observed live). Counters are the byte size
  of an append-only file (O_APPEND writes are atomic); nudge flags are `wx`
  marker files (EEXIST = already set, never re-emit).
- **The token signal, and the byte fallback (PR #484).** Primary signal is the
  real `message.usage` token sum, read from only the last ~256KB tail of the
  transcript (a full-file read is the fallback when the tail has no usage line).
  When no usage line parses at all, transcript byte size ÷ `BYTES_PER_TOKEN_ESTIMATE`
  (4) stands in as a monotonic proxy **on the token scale** — never raw bytes
  against the token ceiling, which was a ~4× over-count that prematurely denied
  healthy agents (the #484 bug). Every decision record carries `ctx_source`
  (`tokens` | `bytes-fallback` | `none`) so logs never conflate the two scales. A
  torn/half-written final transcript line is skipped per-line, preserving the last
  good reading instead of collapsing to the byte fallback.
- **The decision log is debug-gated for the orchestrator.** Orchestrator
  no-agent-id records were 64% of `decisions.jsonl` volume on the hot path of
  every tool call; they only log under `CLAUDE_TURN_BUDGET_DEBUG`. The log
  rotates at 5MB (single `.1` generation) beside the SubagentStop sweep.
- **New heavy agent types must be added to `BUDGETS`.** Unknown types fall to
  `default` (40 soft / 50 hard turns). `general-purpose` — the ultracook /
  cheese-factory full-peer worker — sits at coder tier (75/100) for this reason;
  a new pipeline-scale agent type left off the table gets half a coder's budget.
- **The guard always allows the handback tool past the hard ceiling (2026-10-01).** The deny text tells a starved agent to "return inline". In Conductor, a sub-agent returns through the `SubagentHandback` tool call, and the guard denied it. Over 14 days, the guard denied 209 of 367 handbacks, and one coder session retried 114 times. `HANDBACK_TOOLS` in the guard now exempts that tool before the checkpoint check. The deny message names it. Add any new return-path tool to that set. Do not widen it to tools that do work.
- **The guard allows the final `StructuredOutput` call past a hard wall (PR #1355, merged 2026-10-15).** A workflow agent returns its whole result through `StructuredOutput`. A denial past the hard ceiling loses that result, and the parent sees no output. `STRUCTURED_OUTPUT_TOOL` in `agents/lib/turn-budget-guard.js` exempts that call after the handback check and before the checkpoint check. The decision log records `reason: structured-output`. Bats cases in `tests/turn-budget-guard.bats` cover the exemption. Before the fix, the Workflow tool resumed each blocked agent: 35 `workflow-subagent` resumes, 32 of them already past 180k, so each was denied on its first call. Most main-thread "ran out of context" complaints from 2026-10-12 to 10-16 traced to this loop; the rest were coders that stopped at the soft warning.
- **The soft warning says "keep working", not "wrap up" (2026-10-19).** Agents read "wrap up" as "stop now". They returned `needs-context` with uncommitted edits and about 30k tokens left, and the parent re-dispatched. 145 of 441 agents (33%) got the warning in one week. The warning now names the hard ceiling and says "Do not stop yet". `coder.md` says the warning is not a stop. A hard-ceiling deny still allows an inline final reply, so working up to the ceiling loses no result.
- **Never resume a guard-stopped agent (2026-10-19).** A resumed agent keeps its transcript, and `SubagentStop` resets only the turn counter. 34 of 63 resumes in one week started past the hard ceiling. Every guard text (`FRESH_DISPATCH` in the guard) tells the agent to ask for a fresh dispatch, and `agents/preamble.md` tells the parent the same.
- **`workflow-subagent` and `implementer` run at coder tier (2026-10-19).** Both fell to `default` (50 turns). A project-local `implementer` in the multiplier repository was turn-denied at 51 while a `coder` gets 100. Unknown types still fall to `default`; `judge`, `taste-tester`, and `Plan` stay there because they are short.
- **Context ceilings stay at 150k / 180k (2026-10-19).** Published MRCR 8-needle scores stay near 85–93% to about 256k for Sonnet 4.6 and Opus 4.6, then fall toward 1M. Opus 4.7 regressed to 59% at 256k. No benchmark found measures agentic coding by context size, and most numbers are vendor-reported. The next step is to check whether warned agents fail their task, then A/B a 200k soft cap.

### Measured 2026-09-09: the 90k soft-stop was dead text; the resume brief replaces it

`/session-analytics` over 203 unique coder sub-agent transcripts (Jul–Sep 2026, `~/.claude/projects/*/*/subagents/agent-*.jsonl`, context = `input + cache_read + cache_creation` per assistant message):

- 148 runs crossed 90k. Only 7 checkpointed inside the 90–130k band the prompt asked for. 93% of `blocked: out of context` returns landed at ≥125k (median 138k). The coder checkpoints when the guard hook forces it, not when the prompt asks.
- The return protocol itself is learned: 76/76 high-context bailouts used the `out of context` phrasing, 60 wrote a `.cheese/notes/` file. Note-writing rose from 1/10 (Jul) to 38/44 (Sep); timing did not move.
- 38 resumed coders (dispatch prompt carried a `.cheese/notes/` path): 34 read the note in their first turns, then still spent a median 37k tokens (p25 24k, p75 43k) before their first code write. About 60% of that was `tilth_read`/shell `cat` re-reading source; 12% was `ToolSearch` schema loads. 18 of 38 ran out of context a second time.
- Recovered notes were 10–21 KB with "Goal / Done / Left" headings, 1–3 `file:line` anchors against 12–31 file mentions, and no gate state. Redispatch prompts said "read the note" and carried no `Sites:` field (0/38).

Decision (dotfiles PR #934, easy-cheese PR #652): drop the 90k number from `coder.md`; keep "checkpoint incrementally". Define the checkpoint as a **resume brief** with *Already read* (ranges, do not re-read), *Read next* (anchored sites), *Gates* (command, result, SHA), and *Locked decisions*. `/cook` reads the brief itself and pastes those sections into the redispatch as `Sites:` / `Known-false leads` / `Done means`. Re-measure with the same script (`.context/coder_ctx.py` in the PR #934 workspace, or re-derive from the transcript glob) after a few weeks of resumes.

## Upstream spawn-depth and concurrency caps (July 2026)

Two upstream env knobs sit beside the turn/context guard as runaway backstops
(from the "Practical Sub-Agent Routing" ingest, 2026-07-24):

- `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH` — nested spawning is **on by default,
  three layers deep**; `1` turns it off.[^spawn-depth] (The July ingest said
  that nesting was off by default.) Our registry denies `Agent` on every leaf
  agent (coder, explorer, researcher, reviewer, generalist), and that is the
  primary control — keep `Agent` out of leaf tool lists. A `general-purpose`
  agent can still spawn, which `/xray` uses for its analyst and verifier.
- `CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS` — a small local cap (~6) is easier to
  budget and debug than the documented higher defaults.

Two adjacent facts worth keeping with the caps: the built-in **Explore now
inherits the main conversation's model** (cheap exploration requires our own
explorer def with an explicitly cheap `model:`, not the built-in), and **agent
teams** are experimental with materially higher token + coordination cost —
subagents stay the default unless teammates must talk to each other directly.

**Opus 5 delegation eagerness (2026-07-24).** Claude Opus 5 delegates to
subagents more readily than prior models, which turns these caps from
theoretical backstops into live controls: give orchestrators explicit
delegation criteria or deterministic spawn caps rather than trusting restraint.
The official guide's rules of thumb: don't delegate work finishable in a
handful of tool calls; don't spawn subagents to verify/double-check your own
work (Opus 5 self-corrects natively); one subagent when one suffices.
Delegation still pays on genuinely independent, sizeable tracks. Full deltas:
[[operations/prompting-claude-opus-5]].

*Source: "Practical Sub-Agent Routing" guide (hash ac33ad5418f0c6a0) + "Prompting Claude Opus 5" (hash 9a680a14e9bdf39a) · Updated: 2026-07-24*

[^spawn-depth]: <https://code.claude.com/docs/en/sub-agents> (read 2026-12-22).
[^checkpoint-write]: `agents/lib/turn-budget-guard.js:499-545,603-630`; `tests/turn-budget-guard.bats:269-360`
[^checkpoint-evidence]: <https://github.com/paulnsorensen/dotfiles/issues/552>
[^checkpoint-ops]: <https://github.com/paulnsorensen/dotfiles/issues/894>; `agents/lib/turn-budget-guard.js` `CHECKPOINT_OPS`; `tests/turn-budget-guard.bats` "A2b: a create_file checkpoint"
[^compaction-default]: Claude API compaction: "compaction trigger (default 150K)". Source: Claude Code bundled `claude-api` skill v2.1.337, `python/claude-api/README.md` § Compaction (read 2026-12-12).
[^model-5-5]: Claude Code bundled `claude-api` skill v2.1.337, `shared/model-migration.md` § Migrating to Claude Opus 5.5 and § Migrating to Claude Sonnet 5.5: a 1M context window and one input and output rate for each model (read 2026-12-12).
[^haiku-pricing]: Claude Code bundled `claude-api` skill v2.1.337, `shared/model-migration.md` § Migrating to Claude Haiku 5.5: "two rate cards, chosen by prompt length", with the higher card above 100K tokens (read 2026-12-12).
