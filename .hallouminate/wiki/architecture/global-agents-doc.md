# The global agents doc — what lives where and why

`agents/AGENTS.md` is the single source for cross-project agent preferences.
`dots sync` installs it for Claude, Codex, and Pi.

## Why routing detail lives in the preamble, not the agents doc

Claude and Codex receive both the shared agents doc and `agents/preamble.md`.
The preamble replaces the bundled system prompt through Claude's launcher and
Codex's `model_instructions_file`; the agents doc loads as additional context.
Duplicating routing guidance in both paid its token cost twice, so the preamble
owns task-to-tool routing and the agents doc keeps stable cross-project rules.
Since 2026-11-25 the launchers prepend the tilth preamble, which owns file
routing; `agents/preamble.md` keeps only rules that tilth does not state. See
[[t3-code-launch]].

OMP and Pi use native prompt addenda. Their prompt contracts are not forced through the Claude/Codex preamble installer.

### tilth search v2 graduated to the canonical surface (2026-09-07)

Tilth main removed the temporary `tilth_search_v2` alias and the
`--search-surface` launch flag after the trial graduated. The canonical
`tilth_search` tool now uses the v2 request and response contract.[^tilth-graduation]

All managed MCP entries therefore launch `tilth --mcp --edit`. The preamble
names `tilth_search` directly. Retaining the trial flag prevents the MCP
process from starting, so the flag and tool name must move together.

[^tilth-graduation]: Tilth main `src/main.rs`, `src/mcp/mod.rs`, and `src/mcp/tools/definitions.rs`; dotfiles `agents/preamble.md:17` and `agents/mcp/registry.yaml:31-35`.

### Sub-agent tool rules live in the agents doc (2026-11-21)

The preamble replaces only the parent's system prompt.
Sub-agents load their definition body and the agents doc, but not the preamble.
Thus the agents doc owns one short `## Tools (including subagents)` block for sub-agents.
The block covers tilth file routing, an explicit hallouminate `corpus`, and `jq` null guards.
Two grounding rules join it: pass `repo:<name>:wiki` in a repository with its own wiki, and stop grounding after `hallouminate: not configured for this repo`.
The agents-doc instruction budget rose to 1000 tokens to hold them.
Other surfaces refer to that block; do not copy it into agent bodies or skills.
Explore and Plan set `omitClaudeMd: true`, so their bodies keep their own tilth lines.
The block names Claude and Codex because Pi and OpenCode use native file tools.[^subagent-tools]

Claude sub-agents need the full Tilth tool names in the instructions they load.
For example, the server lists `tilth_read`, but Claude calls `mcp__tilth__tilth_read`.
The bare name can fail even when the server is connected.
Keep the names and array arguments in the shared Tools section and in the two agents that skip it.[^tilth-names]

[^subagent-tools]: `agents/AGENTS.md` `## Tools (including subagents)`; `claude/agents/Explore.md:5`; `chezmoi/dot_pi/private_agent/APPEND_SYSTEM.md:5`; a 10-day hallouminate session review found hook blocks on 57 of 86 Read calls, 13 of 17 Write calls, and 304 of 1751 Bash calls, `jq` "Cannot iterate over null" failures, and 6 of 11 corpus-less `backlinks` failures.
[^tilth-names]: `agents/AGENTS.md:58-63`, `agents/registry.yaml:137-140`, `agents/lib/tool-reroute/native.js:52-78`, `claude/agents/Explore.md:5-13`, `claude/agents/Plan.md:5-13`.

*Source: Claude Tilth registration and agent instructions · Updated: 2026-12-18*

### Worktree session ownership

The global preferences keep one pointer to `/wt` (formerly `/worktree-session`) for isolated work.
Detailed standing instructions exceed the source and assembled-stack token budgets.
The skill selects session ownership before checkout creation and verifies destination permissions before edits.
Its conditional references separate T3 routing from standalone Claude, Codex, OMP, and Pi capability discovery.
It replaces `/worktree`, whose checkout-and-`cd` procedure does not create an isolated editing session.
The `wt` checkout helper and `ccw` Claude launcher remain available.
The shared pointer reaches Pi, which does not load the execution preamble.[^worktree-session]

The pointer also covers work in another repository (2026-12-07).
A session guard limits writes to the session's own checkout.
The T3 tool rules start a new thread only when the user asks.
Thus a crabbot session that had to change dotfiles stopped and asked the operator.
The operator decided that cross-repository work always goes through `/wt`.
The global rule names only `/wt`; the skill owns the route, so the rule does not go stale when routes change.
In T3, `/wt` treats that standing rule as the user's request for a new conversation and does not ask first.
It launches a thread in the target project from the remote default branch.
It does not use `delegate_task` worktree isolation, because that isolation starts from the parent's commit in the wrong repository.
The Claude Desktop route also starts without asking (2026-12-28): `start_session` with `initiation:"user_asked"` accepts the other repository as `cwd`.
The one-line rule fits the `agents/AGENTS.md` and global stack ceilings; only the Pi stack ceiling rose, to 1335.[^cross-repo-wt]

Offline `/wt` eval cases must name their case-local synthetic capability and Git observations in the case request.
The evaluator sends only the case request; it does not list the staged fixture files.
Without named observations, a model can treat absent T3 tools in the evaluator as real scenario incapability.
A commit comparison needs explicitly observed commits; it must not infer them.
Each case keeps its own fixtures, so holdout cases share no evidence.
The skill reports `ready` only on destination evidence, so cases must supply that evidence as named observations.[^worktree-session-evals]
These offline cases do not prove live launch, permission verification, or dirty-state preservation.
Production policy and test guards do not change for them.
A previous validation run used an unreferenced fixture file and no hashes, so its result is confounded.

[^worktree-session]: `agents/AGENTS.md` (Authority); `skills/wt/SKILL.md`; `skills/wt/references/`; operator decision on 2026-11-01; renamed from `worktree-session` on 2026-11-21.
[^cross-repo-wt]: `agents/AGENTS.md` (Authority); `agents/instruction-budgets.toml`; `skills/wt/references/t3.md` (Work in another repository); `skills/wt/references/claude-desktop.md`; `skills/wt/evals/evals.json` case 28; operator decision on 2026-12-07.
[^worktree-session-evals]: `skills/wt/evals/evals.json`; `skills/wt/SKILL.md` (Flow, steps 5 and 6); installed skillz `_candidate.stage_task` and `_evaluator._prompt`; skillz `references/eval-formats.md:44` and its experiments reference require named fixture paths.

*Source: worktree-session eval-fixture repair session · Updated: 2026-11-01*

## Outcome-first verification

In the November 7–December 6 session review, four exchanges showed an immediate repeat of an instruction. Only one clearly deferred authorized work: the agent left review findings for later. The other three involved a checkout conflict or permission checks. The shared rule therefore treats severity as a guide to order, not a reason to drop a requested fix. One blocked item does not block independent fixes or grant extra permission.[^review-deferral]

[^review-deferral]: `agents/AGENTS.md` (Authority); session-analytics checkpoint `session-deferrals-dec7`, revision `rev-dacc5305b512` (369 eligible exchanges across 113 sessions).

Completion evidence must address the requested outcome, not only a passing test suite.
For simplification work, the remaining complexity matters as much as the implementation's correctness.[^outcome-verification]

Local checks exercise changed code or configuration. Full suites belong in CI unless requested or required by the repository.
The preamble asks the parent to verify the integrated result without prescribing a full local run.
This avoids repeating CI without losing the failing and passing examples for a bug fix.[^outcome-verification]

Checking the base, local edits, and related PRs helps an agent resume work instead of starting a duplicate.
Easy Cheese selects the workflow when the user does not name a skill.
The old blanket PR rule confused write access with permission to publish. Prefer a PR on user-owned repositories; require explicit permission elsewhere.
A request to open a PR stops short of a request to land it.[^delivery-defaults]

[^delivery-defaults]: `agents/AGENTS.md:3-5`, `agents/AGENTS.md:20-23`, `agents/AGENTS.md:86-96`; operator decision on 2026-12-26.

Dispatch validation belongs before spawning, not only inside the worker's refusal gate.
The parent supplies the review mode or the coder's completion criteria and scope fence.
This avoids paying for a worker whose only result is a missing-contract refusal.[^dispatch-preflight]

Instruction assertions and token budgets verify the deployed contract, not model adherence or a measured speed improvement.
A later outcome audit must check whether agents satisfy user goals with less repeated work.

The acceptance rules (PR #1328, 2026-10-14) address a recurring failure: agents reported green tests or an open PR while live behavior stayed broken.
The rules ask for one representative task with its exact input and real entrypoint, and an acceptance check that rejects the current broken behavior.
That check keeps the real boundaries; mocks belong only in separate offline tests.
Completion then needs proof that the check passes on the final artifact and fails on a broken case.[^acceptance-rules]
Behavioral acceptance research from 2026-10-17, re-checked on 2026-12-20, supports the same shape.
A check must fail on a known-broken case and pass on a known-working reference, and an unexpected error must not satisfy a success scenario.[^acceptance-research]

[^acceptance-rules]: `agents/AGENTS.md:47-51` and `agents/AGENTS.md:78-79`; PR #1328 description.
[^acceptance-research]: easy-cheese wiki `research/behavioral-acceptance-ears-loops.md` (<https://github.com/paulnsorensen/easy-cheese/blob/main/.hallouminate/wiki/research/behavioral-acceptance-ears-loops.md>); refresh report `~/.local/share/cheese/paulnsorensen-dotfiles/research/behavioral-acceptance-ears-loops-refresh/behavioral-acceptance-ears-loops-refresh.md`.

*Source: PR #1328 and behavioral acceptance research refresh · Updated: 2026-12-20*

### Ask what must be true, before work and before a claim (2026-12-27)

The operator wants each agent to question itself at two moments: before it starts work, and before it says that something is done or true.
The question is “What must be true for this to be 100% done?” or “100% true?”.
The acceptance rules cover only code and configuration. The question also covers research, reviews, and factual claims.

Each moment has its own rule, next to the step that it controls.
The first rule is in Verification, before the rule to name one exact input, because the answers become the acceptance conditions.
The second rule is in Evidence, before the final acceptance run. It also tells the agent to look for evidence against its own claim.

The operator approved higher token ceilings for this rule instead of cuts to other rules.
OMP does not load the global doc, so it does not have the rule. Its addendum is at its 500-token ceiling.[^must-be-true]

A small live comparison did not show a benefit.
Two Claude Code runs with the old doc and two with the new doc implemented a four-line spec with one condition that the repository could not prove.
All four runs reported that condition as unverified, and no run wrote the question in its visible output.
Use session data or a harder task before you claim that the rule changes behavior.

[^must-be-true]: `agents/AGENTS.md:46` and `agents/AGENTS.md:76-77`; `agents/instruction-budgets.toml`; `tests/phase-agent-handoff.bats`; operator decision on 2026-12-27.

*Source: operator request · Updated: 2026-12-27*

[^outcome-verification]: `agents/AGENTS.md:38-51`, `agents/preamble.md:41`, `AGENTS.md:57-66`; [focused local checks in skillz-that-grillz](https://github.com/paulnsorensen/skillz-that-grillz/pull/898/changes).
[^dispatch-preflight]: `agents/preamble.md` and `tests/phase-agent-handoff.bats`.

## eatmydata for throwaway test I/O (2026-10-24)

`agents/AGENTS.md` tells agents to wrap throwaway test suites, gates, and builds in `eatmydata <cmd>` when `eatmydata` is on PATH.
`eatmydata` uses LD_PRELOAD to make fsync, fdatasync, and sync no-ops for the wrapped process tree.[^eatmydata]

On crabbot, the `io full avg60` alert stayed above 40% all day.
The NVMe was 90–95% busy at 17–23 MB/s, with about 97 cache flushes/s and 66 ms write wait.
One skillz e2e test made 1,012 fsyncs in 150 s; 16 xdist workers match the observed flush rate.
On ext4, each fsync also forces a journal commit for all pending small-file metadata.

The rule excludes commands that write data you keep and tests that check durability or crash recovery.
`packages/packages.yaml` installs it on macOS and Linux as the brew formula `libeatmydata`. The PATH check stays, because a machine can lack it until its next `dots sync`.

On macOS, `eatmydata` runs the command but skips almost no syncs. Two limits cause this:[^eatmydata-macos]

- System Integrity Protection drops the injected library when a system program such as `/bin/sh` starts. `bin/qjust` and `bin/qrun` use `/bin/sh`, so `eatmydata qjust check` loses the library at once.
- The library only replaces calls in programs that are linked with a flat namespace. Python and a normal C program still make real `fsync` and `F_FULLFSYNC` calls.

Do not expect a faster gate on macOS, and do not read a macOS timing as evidence about `eatmydata`.

The `eatmydata` wrapper treats its first argument as the program, so `eatmydata FOO=1 cmd` fails; use `FOO=1 eatmydata cmd`.
The rule raised the `agents/AGENTS.md` ceiling to 850 and the global and Pi stacks to match.

[^eatmydata]: `agents/AGENTS.md` (Verification); `agents/instruction-budgets.toml`.
[^eatmydata-macos]: Measured on 2026-12-23 with libeatmydata 131 on macOS 26.7.2: `fsync` on a pipe, which fails when it is real, and 200 `F_FULLFSYNC` calls. Upstream issue: <https://github.com/stewartsmith/libeatmydata/issues/34>.

## Queue heavy commands with qrun and top-level Just calls with qjust (2026-12-17)

Agents use `qrun` for builds, full test suites, benchmarks and installs, and `qjust` for every top-level Just call in every repository. They run Git, lint, format and single tests directly, because the rule used to say only "large" and each agent guessed. For example, `qrun cargo build` and `qjust check` can run together. Use `VAR=value eatmydata qjust check` for a throwaway gate when available. Omit `eatmydata` for retained writes. Keep servers and watchers outside the queue. Use plain `just` inside recipes. These are agent instructions, not a shell guard.[^qrun]

A `qrun: waiting:` message means the command has not started. The wrapper retries automatically. By default, after ten minutes of active waiting it gives up with exit 75 and the last reason. Never remove locks or retry unwrapped. Every command needs one slot. The [qrun foreground queue](./qrun.md) sizes the queue from the available CPUs and checks live load and memory before each start.[^qrun]

[^qrun]: `agents/AGENTS.md` (Verification), `bin/qjust:2`, `bin/qrun:3`, `scripts/qrun_slots.py#reserve`, `scripts/qrun_capacity.py#capacity`.

PR #1980 added two rules (2026-12-26). Never queue an agent or its launcher, because it can hold a slot while its children wait for one. Report a queue timeout instead of retrying: after 6 of 34 timeouts, the same command appeared again within five minutes. The rule also names focused checks as direct commands, because 12 queued calls in 144 sessions targeted a single JavaScript test file.[^qrun-analytics]

[^qrun-analytics]: PR #1980 description; folded into PR #1982.

*Source: agent rules and queue implementation · Updated: 2026-12-27 · Supersedes: the undefined "large commands" rule of 2026-12-16*

## Output rules for succinct and clear text (2026-12-06)

The shorter Communication section keeps the reader model from Anthropic's guide: assume the reader did not see the work.
It replaces repeated advice about clarity with two concrete requests: explain the effect and recommend an option with its tradeoff.[^output-rules]
The earlier comparison below tested the original guide text, not this revision.[^fable-prompting]

The hard limits are gone: 20 and 25 words for a sentence, one instruction for each sentence, and three words for a noun cluster.
The guide says that Fable 5.2 follows such limits closely, so they can make its prose choppy.
The guide says to remove them before the clear text goes in.
The repository `AGENTS.md` § Writing style restated the sentence limits, so it now points to the global doc.
The OMP addendum keeps its own Communication block with the limits, because no test covered OMP.

A live comparison on 2026-12-06 gave three prompts to Claude Code 2.1.337 and codex-cli 0.166.0 for each of three wordings.
The first wording was the merged text of PR #1763: five short reader rules with the hard limits.
The second wording was a short paraphrase of Anthropic's text without the hard limits.
The third wording was Anthropic's text.
Two fresh-context judges, one on Opus and one on Fable, ranked the unlabeled answers for a reader who did not see the work.
Anthropic's text took first place in 7 of 12 rankings, the paraphrase in 3, and the merged text in 2.
The mean rank was 1.58 for Anthropic's text, 2.08 for the paraphrase, and 2.33 for the merged text.
Each margin was slight and each answer is one sample, so the result shows a direction and is not a proof.[^output-rules]

Two earlier rules did not help.
A paragraph limit of six sentences did not make text clear.
A rule to give the reason with each claim made Codex add "because" to almost every bullet, and both judges marked that pattern as a defect.

The December 6 wording cost 209 tokens more than the doc before PR #1763.
At that point the source ceiling rose from 1080 to 1210, the Claude and Codex stacks from 1650 to 1780, and the Pi stack from 1195 to 1325.[^output-rules]
Codex also sets `model_verbosity`; see [[harnesses/codex]].

[^output-rules]: `agents/AGENTS.md` (Communication); `AGENTS.md` (Writing style); `agents/instruction-budgets.toml`.
[^fable-prompting]: Anthropic, “Prompting Claude Fable 5.2.” <https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/prompting-claude-fable-5-2> (fetched 2026-12-06).

*Source: global instructions and operator decision · Updated: 2026-12-26 · Supersedes: verbatim writing guidance and unconditional PR publication*

## Shell reads in compound commands (2026-12-27)

The Tools section says that one shell file reader in any segment of a Bash command blocks the full command.
It replaces the sentence "You may filter command output with `grep` in a pipe."

**Why:** the old text was correct, but agents did not apply it to compound commands.
In 30 days of Claude logs, 1,069 of 23,638 Bash calls were blocked by `tool-reroute`, and 1,038 of the blocks (97%) were compound commands.
One segment read a file, so the hook blocked every segment.
About 70% of the targets were not files of the current repository: scratch files, logs, saved output, and other checkouts.
The second half of the rule covers the save-then-filter shape: pipe the command into the filter.

**Evidence:** a replay round ran fresh headless Claude sessions on Opus 5.6 with live hooks and the deployed preamble.[^segments-replay]
The main session read a copy of this doc with the edit in place.

| Doc version | Tokens (o200k / cl100k) | Blocked trials on the three tasks that block | Right answers |
|---|---:|---:|---:|
| Before | 1,267 / 1,269 | 7 of 9 | 10 of 11 |
| 59-word wording that names each reader | 1,335 / 1,337 | 0 of 9 | 10 of 11 |
| Shipped wording | 1,302 / 1,304 | 0 of 9 | 10 of 11 |

The longer wording also cut blocked trials from 8 of 24 to 1 of 24 as appended text, and from 6 of 6 to 0 of 6 in a dispatched sub-agent.
The shipped wording has only the 11 trials in the table. It won because it costs 35 tokens, not 68.

**Limits:** three tasks carry the whole effect, and the tasks were chosen to provoke the block.
Do not forecast the field drop from the replay drop.
Sonnet, Codex, and long sessions are untested.
After deployment, compare the weekly share of blocked Claude Bash calls with the 6.1% to 6.2% of the two weeks before 2026-12-27.

[^segments-replay]: Replay round of 2026-12-27: 24 trials for the longer wording as appended text against 24 with neutral text, 6 against 6 in a sub-agent, and 33 for the doc edit (11 for each row of the table). The scripts and raw results are local evidence in `.cheese/explore/climb/t2/` of the authoring worktree; the pull request that added this section holds the summary.

## Facts moved out of the agents doc (still true, just not standing context)

- **Agent permission modes**: `acceptEdits` and `bypassPermissions` only
  suppress the Edit/Write dialog — they do **not** bypass the Bash/MCP
  allowlist. In sandboxed environments (Conductor, fresh worktree sessions),
  isolated agents may lack `git push` / `gh pr create` permissions. Pattern:
  isolated agents do code work + commit only; the orchestrator pushes / opens
  the PR (Rule 11's worktree carve-out references this).
- **Agent nesting**: Claude Code supports 1 level of sub-agent nesting.
  Orchestrators that need to fan out should be skills — they run inline in the
  caller's context, so their `Agent()` calls are first-level.
- **Evidence-discipline rationale**: live Rule 5 consolidates the former Rules
  12/13 (absence claims and re-derivation on pushback). It remains an
  output-gate rather than a dispositional request: a negative claim must name
  its checked scope, candidate mechanisms, and evidence, while contrary user
  evidence triggers a source reread and correction. The exact longer wording
  remains in `archive/agents-rules.md`.

Related: [[architecture/agents-dir]] · [[harnesses/index]] ·
[[operations/sync-and-chezmoi]]

## Measured and enforced instruction payload

The September 15 rewrite separates stable preferences from execution rules.
`agents/AGENTS.md` owns scope, communication, coding invariants, and completion.
`agents/preamble.md` owns tools, wiki use, and delegation. Since 2026-11-25 the tilth preamble owns file routing.
OMP keeps a separate native addendum because it loads neither shared file.
Skills own phase procedures; agent definitions own model selection.
This removes mandatory delegation, fixed grounding-call quotas, and duplicated model tables from standing context.
These removals follow ownership and simplicity, not a measured causal effect on failures.

The existing budget helper measures both tokenizers and rejects undeclared instruction sources.[^1]
Run `bin/agent-instruction-budget agents/instruction-budgets.toml`.
The following counts record the September 15 rewrite; current ceilings live in `agents/instruction-budgets.toml`.
The counts cover concatenated repository-owned source text only.
They exclude native prompts, tool schemas, loaded skills, agent bodies, user messages, and external instructions.

| Source or stack | Before o200k / cl100k | After o200k / cl100k | Ceiling on 2026-09-15 |
|---|---:|---:|---:|
| Shared AGENTS | 1,021 / 1,029 | 463 / 463 | 550 |
| Shared preamble | 1,227 / 1,231 | 435 / 436 | 500 |
| Global Claude and Codex | 2,248 / 2,260 | 898 / 899 | 1,050 |
| OMP addendum | 816 / 820 | 419 / 422 | 500 |

Claude's default wrappers use `--system-prompt-file`; Codex uses `model_instructions_file`.
OMP and Pi load their managed addenda natively.
The new ceilings prevent size regression; they do not prove better instruction adherence.
No controlled before-and-after agent evaluation runs in this change.

### Session evidence for retained rules

Seven successful report/query calls inspect reachable logs in `[2026-08-16, 2026-09-16)`.
Calls use distinct `(harness, sessionId, tool_use_id)` keys.
Results use the same join keys, with `bool_or(is_error = 'true')` per key.

| Harness | Calls | Sessions with calls | Joined results | Flagged errors |
|---|---:|---:|---:|---:|
| Claude | 42,811 | 1,319 | 42,765 | 2,239 |
| Codex | 6,367 | 118 | 6,367 | 0 |
| OMP | 63,796 | 764 | 63,792 | 2,947 |

Observed tool dates differ: Claude ends September 13, Codex ends September 2, and OMP ends September 15.
Codex result text contains failures despite zero flagged errors; do not compare cross-harness success rates.
OMP `write` includes device calls, so its errors are not a file-write failure rate.
Inspected errors include unsupported Tilth fields, invalid edit ranges, missing paths, and unmet tool prerequisites.
These examples support current-schema checks, bounded edits, and prerequisite repair before retries.
Claude Bash has 67 repeated failed-input groups within sessions, with 80 additional flagged failures.
OMP Bash has eight such groups, with ten additional flagged failures.
These counts support checking evidence before repeating a failed call; they do not identify every repeat as waste.
Canonical delegation tables do not measure all harnesses equally, so they do not justify compulsory delegation.

## What to remove from CLAUDE.md for newer models

Anthropic's post "Rethinking Claude Code best practices" says that instruction text written for older models can work against a newer model. The post lists what to remove from `CLAUDE.md` and when a hard rule becomes a deny rule, a hook, or a CI check. The source page is [[sources/rethinking-claude-code-best-practices]].

- Remove descriptions of the code such as a folder tour, "think hard" nudges, all-caps `IMPORTANT` and `MUST`, step-by-step procedures, fixes for an old model's mistake, and anything a tool can check.
- Keep what the model cannot see in the code, and give each kept rule its reason. The reason also tells the model where the rule does not apply.
- A "never" or "always" in an instruction file is still up to the model. A rule that must not be broken becomes a deny rule, a hook, or a CI check. One plain sentence stays in the instruction file, because auto mode and Project threads read it.
- `/doctor prompt-audit` checks instruction files and skills against the running model. It is interactive, so the operator runs it after each model change.

Audit of this repo on 2026-12-19:

- `AGENTS.md`, `CLAUDE.md`, `agents/AGENTS.md`, and `agents/preamble.md` contain no all-caps emphasis and no "think hard" nudge.
- The root `AGENTS.md` carried one folder tour, the `Layout` line. The line is removed. Its one fact that the code does not show, the frozen gate files under `harness-climb/gates/`, moved to the gotcha list.
- All-caps emphasis remained in `agents/agent_definitions/whey-drainer.md`, `agents/agent_definitions/worktree-content-digest.md`, and `skills/tui-design/SKILL.md`. Each rule is now a plain sentence with its reason. The OMP copies of the two agents already used plain sentences.
- In a local session, hooks and deny rules already enforce the tilth routing rule and the secret-file rule. A cloud session on this repo loads neither. See [[architecture/unattended-session-controls]]. `tests/agent-instruction-budget.bats` enforces the size ceilings.

*Source: [[sources/rethinking-claude-code-best-practices]] · Updated: 2026-12-19 · Supersedes: none*

## Historical budget hypothesis

No checked vendor source defines a universal optimum for the aggregate always-on global instruction stack. Anthropic instead advises keeping each `CLAUDE.md` below 200 lines because longer files consume context and reduce adherence; imports still load into context, while path-scoped rules and skills avoid unconditional loading.[^4] OpenAI documents a configurable 32 KiB combined budget for the project `AGENTS.md` chain, but current Codex source assembles global user instructions separately; the 32 KiB value is a truncation limit, not an adherence target.[^5][^6]

The earlier hypothesis proposed 4,000–5,000 tokens, a 5,500-token warning, and a 6,500-token ceiling.
The September 15 size-regression ceilings supersede that proposal; neither proposal establishes an optimal instruction size.

Primary research supports minimizing unconditional instructions but supplies no direct `AGENTS.md`/`CLAUDE.md` token threshold. IFScale found model-specific adherence loss as simultaneous constraints increased; Lost in the Middle found position-sensitive use of long-context evidence; and an EMNLP 2025 study found task degradation from longer inputs even with perfect retrieval.[^7][^8][^9] These results justify local A/B evaluation rather than treating token count alone as instruction quality.

### Allocation by responsibility

| Responsibility | Working allocation |
|---|---:|
| Cross-project invariants | 1,400–1,700 tokens |
| Tool and harness routing | 900–1,200 tokens |
| Execution workflow | 700–900 tokens |
| Communication preferences | 300–500 tokens |
| Reserve | 400–700 tokens |

The allocation is for the effective stack, not individual files. Splitting prose into files improves ownership but saves no context when every file still loads.

### What earns standing context

- Keep cross-project invariants, concise routing defaults, essential workflow gates, and compact communication preferences always on.
- Put repository commands, layout, and local gates in project `AGENTS.md`/`CLAUDE.md` files.
- Load file-type and subsystem rules conditionally where the harness supports it.
- Put procedures and phase schemas in skills or agent definitions, enforced prohibitions in settings/hooks, and rationale or learned facts in the wiki.
- Compare representative coding tasks before claiming better adherence or task quality from shorter prompts.
- Treat token ceilings as size-regression checks, not behavioral evaluation results.

The complete research report is retained in the durable cheese corpus.[^10]

[^1]: `agents/instruction-budgets.toml`, `bin/agent-instruction-budget`, `tests/helpers/agent_instruction_budget.py` and its `.lock`, `tests/agent-instruction-budget.bats`.
[^4]: Anthropic, “How Claude remembers your project.” <https://code.claude.com/docs/en/memory> (fetched 2026-07-28).
[^5]: OpenAI, “Custom instructions with AGENTS.md.” <https://learn.chatgpt.com/docs/agent-configuration/agents-md> (fetched 2026-07-28).
[^6]: OpenAI Codex source: `codex-rs/core/src/agents_md.rs` and `codex-rs/config/src/config_toml.rs`, <https://github.com/openai/codex> (fetched 2026-07-28).
[^7]: Jaroslawicz et al., “How Many Instructions Can LLMs Follow at Once?” <https://arxiv.org/abs/2507.11538>.
[^8]: Liu et al., “Lost in the Middle: How Language Models Use Long Contexts.” <https://aclanthology.org/2024.tacl-1.9/>.
[^9]: Du et al., “Context Length Alone Hurts LLM Performance Despite Perfect Retrieval.” <https://arxiv.org/abs/2510.05381>.
[^10]: `~/.local/share/cheese/paulnsorensen-dotfiles/research/effective-global-instruction-stack/effective-global-instruction-stack.md`

*Source: effective-global-instruction-stack research · Updated: 2026-07-28 · Supersedes: treating mechanical next-boundary ceilings as ideal target sizes*

### The Sliced Bread guide comes from sliced-bread-architecture (2026-12-26)

The global doc and the OMP addendum name `~/.agents/skills/sliced-bread-review/references/sliced-bread.md`.
The `sliced-bread-architecture` repository owns the guide, and its CI keeps the copy in that skill identical to its `reference/sliced-bread.md`.
Each `dots sync` installs that repository's skills, so each sync also updates the guide.
Every machine has the path, because the skill install writes `~/.agents/skills` for Codex and the registry does not limit that repository to a harness or a host.

Do not name the one-page copy at `~/.agents/skills/cheese/references/sliced-bread.md`.
Easy-cheese writes that copy by hand, and nothing compares it with the owner's guide.

Dotfiles used to deploy its own copy to `~/.agents/reference/sliced-bread.md`.
The copy did not change after 2026-07-28, while the owner's rules did: they now treat two concrete uses as normal evidence, not as a hard requirement.
The copy also had no stated moment to read it. In the last month 3 Claude sessions opened it, while 184 sessions edited code.
So the global doc now says to read the guide before a new directory or abstraction. Do not bring back a local copy.[^shared-reference]

The install script deletes the old deployed copy. `.chezmoiremove` cannot do it: `.chezmoiignore` covers `.agents/**`, and an ignore rule wins over a remove rule without an error.

### What the December audit added to the shorter doc (2026-12-27)

PR #1983 shortened the global doc while the audit PR was open. Its text is the base, and its rules for publishing, unrelated failures, and local checks won over the audit wording.
The audit adds these rules:

- **Wheypoint:** the rule has two parts. Agents checkpoint after a major decision or finished phase, because the operator wants context preserved during a session. On stop, they checkpoint again only for work or discussion that no checkpoint or PR holds. The old rule named only "on stop", but an agent sees the end of a turn, not the end of a session. 79 of 261 Claude sessions that edited files ran it between 2026-11-27 and 2026-12-26.
- **Sub-agents:** they load the whole doc, so one line tells them which rules are not theirs.
- **Approval:** the rule names hooks, permission rules, and CI checks, because "guard changes" did not say what a guard is.
- **Live-call budget:** the line is gone, because it has no default and works only when a task sets a budget.

tilth#492 limits the tilth preamble to tool use.
`agents/preamble.md` therefore carries three rules that only the tilth preamble held: never skip hooks or safety checks, do not guess URLs, and do not write harmful code.
Do not add the fourth tilth rule, to run the full gate once at the end. The operator leaves full suites to CI.
Merge and deploy the dotfiles side first, so that no session runs without the three rules.

Only the preamble ceiling rises, from 575 to 600.[^december-audit]
Earlier revisions consolidated numbered rules into behavior and coding-principle sections.
The September 15 rewrite removes numbered-rule duplication.
The older thirteen-rule block remains at `archive/agents-rules.md`; the archive does not deploy.[^rules-archive]

[^shared-reference]: `agents/AGENTS.md` (Implementation); `chezmoi/dot_omp/private_agent/APPEND_SYSTEM.md`; `skills/_registry.yaml`; `chezmoi/.chezmoiscripts/run_onchange_after_install-agents-doc.sh.tmpl`; `tests/install-agents-doc.bats`.
[^december-audit]: `agents/AGENTS.md`; `agents/preamble.md`; `agents/instruction-budgets.toml`; PR #1982 and PR #1983; <https://github.com/paulnsorensen/tilth/pull/492>; operator decisions on 2026-12-26 and 2026-12-27; audit report `~/.local/share/cheese/paulnsorensen-dotfiles/research/global-agents-doc-audit/global-agents-doc-audit.md`.
[^rules-archive]: `agents/AGENTS.md`; `archive/agents-rules.md`; `archive/README.md`
