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
Thus the agents doc owns one short `## Tools` block for sub-agents.
The block covers tilth file routing, an explicit hallouminate `corpus`, and `jq` null guards.
Two grounding rules join it: pass `repo:<name>:wiki` in a repository with its own wiki, and stop grounding after `hallouminate: not configured for this repo`.
The agents-doc instruction budget rose to 1000 tokens to hold them.
Other surfaces refer to that block; do not copy it into agent bodies or skills.
Explore and Plan set `omitClaudeMd: true`, so their bodies keep their own tilth lines.
The block names Claude and Codex because Pi and OpenCode use native file tools.[^subagent-tools]

[^subagent-tools]: `agents/AGENTS.md` `## Tools`; `claude/agents/Explore.md:5`; `chezmoi/dot_pi/private_agent/APPEND_SYSTEM.md:5`; a 10-day hallouminate session review found hook blocks on 57 of 86 Read calls, 13 of 17 Write calls, and 304 of 1751 Bash calls, `jq` "Cannot iterate over null" failures, and 6 of 11 corpus-less `backlinks` failures.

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
The Claude Desktop route still asks, because a proposal card cannot name a repository.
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
[^worktree-session-evals]: `skills/wt/evals/evals.json`; `skills/wt/SKILL.md:59-70`; installed skillz `_candidate.stage_task` and `_evaluator._prompt`; skillz `references/eval-formats.md:44` and its experiments reference require named fixture paths.

*Source: worktree-session eval-fixture repair session · Updated: 2026-11-01*

## Outcome-first verification

In the November 7–December 6 session review, four exchanges showed an immediate repeat of an instruction. Only one clearly deferred authorized work: the agent left review findings for later. The other three involved a checkout conflict or permission checks. The shared rule therefore treats severity as a guide to order, not a reason to drop a requested fix. One blocked item does not block independent fixes or grant extra permission.[^review-deferral]

[^review-deferral]: `agents/AGENTS.md` (Authority); session-analytics checkpoint `session-deferrals-dec7`, revision `rev-dacc5305b512` (369 eligible exchanges across 113 sessions).

Completion evidence must address the requested outcome, not only a passing test suite.
For simplification work, the remaining complexity matters as much as the implementation's correctness.[^outcome-verification]

The parent owns the final integrated gates.
Workers use focused checks during implementation.
Successful evidence remains reusable only while its relevant code, configuration, dependencies, and environment remain unchanged.
Read-only analysis and unchanged handoffs do not justify another code test suite.
These defaults preserve explicit repository gates for changed source and configuration.[^outcome-verification]

Dispatch validation belongs before spawning, not only inside the worker's refusal gate.
The parent supplies the review mode or the coder's completion criteria and scope fence.
This avoids paying for a worker whose only result is a missing-contract refusal.[^dispatch-preflight]

Instruction assertions and token budgets verify the deployed contract, not model adherence or a measured speed improvement.
A later outcome audit must check whether agents satisfy user goals with less repeated work.

[^outcome-verification]: `agents/AGENTS.md`, `agents/agent_definitions/coder.md`, and root `AGENTS.md`.
[^dispatch-preflight]: `agents/preamble.md` and `tests/phase-agent-handoff.bats`.

## eatmydata for throwaway test I/O (2026-10-24)

`agents/AGENTS.md` tells agents to wrap throwaway test suites, gates, and builds in `eatmydata <cmd>` when `eatmydata` is on PATH.
`eatmydata` uses LD_PRELOAD to make fsync, fdatasync, and sync no-ops for the wrapped process tree.[^eatmydata]

On crabbot, the `io full avg60` alert stayed above 40% all day.
The NVMe was 90–95% busy at 17–23 MB/s, with about 97 cache flushes/s and 66 ms write wait.
One skillz e2e test made 1,012 fsyncs in 150 s; 16 xdist workers match the observed flush rate.
On ext4, each fsync also forces a journal commit for all pending small-file metadata.

The rule excludes commands that write data you keep and tests that check durability or crash recovery.
The PATH check is explicit because not every machine has `eatmydata`.
The `eatmydata` wrapper treats its first argument as the program, so `eatmydata FOO=1 cmd` fails; use `FOO=1 eatmydata cmd`.
The rule raised the `agents/AGENTS.md` ceiling to 850 and the global and Pi stacks to match.

[^eatmydata]: `agents/AGENTS.md` (While editing); `agents/instruction-budgets.toml`.

## Queue large commands with qrun and top-level Just calls with qjust (2026-12-16)

Agents use `qrun` for large commands and `qjust` for top-level Just calls in every repository. For example, `qrun cargo build` and `qjust check` can run together. They share a limit per user across sessions and repositories. `qjust` is shorthand for `qrun just`. Use `VAR=value eatmydata qjust check` for a throwaway gate when available, but omit `eatmydata` for retained writes. Keep servers and watchers outside the queue. These are agent instructions, not a shell guard.[^qrun]

A `qrun: waiting:` message means the command has not started. It names the limiting resource, a surviving command or a busy admission lock. A short pause between starts stays quiet. If other commands keep starting first, the wrapper explains that delay too. It checks again every half second and reports a change of reason. Work can start before another job exits if capacity returns. Never remove lock files or retry unwrapped. The queue does not promise FIFO order or change the worker count inside a command.[^qrun]

### How qrun uses allocated CPUs and memory headroom

`qrun` limits new starts to prevent thrashing, not to keep CPUs idle. A one-minute load equal to the logical CPU count still allows overlap. Excess load reduces the limit, never below one by itself. Linux also checks CPU affinity, each ancestor's CPU quota and sustained CPU stalls. Missing metrics allow at most one job. Known memory pressure still pauses starts. Running jobs keep their slots even if the limit drops.[^qrun]

Linux checks host memory and each cgroup v2 ancestor, including the user slice. An unlimited leaf can still exhaust its parent. Check for memory stalls even at a namespace root with no visible limits. Compare each group's usage to its own `memory.high` and `memory.max`. Credit half the inactive file cache so idle cache alone need not block the queue. Reserve one eighth of memory, up to 4 GiB. Above that reserve, allow one job plus one more for every 3 GiB of headroom. Current usage already includes the running jobs. Pause at the reserve or when memory stalls reach 5% over ten seconds. macOS budgets one slot per 4 GiB of physical memory, at least one, and pauses on a memory warning or critical pressure, even if the size lookup fails. These estimates cannot guarantee that a command will fit.[^qrun]

### Foreground commands and slot ownership

Noninteractive zsh finds both wrappers in the dotfiles `bin/` directory. They use the Python 3 standard library. The wrappers share `~/.cache/codex-tmp` across sandboxes with different `TMPDIR` values. `qrun.admit.lock` protects the check and claim, not the job. Starts are one second apart so the next caller can measure the effect of a new job. Ctrl-Z during admission releases the locks before stopping. On `fg`, the wrapper checks capacity again.[^qrun]

The first slot stays at `qrun.lock`. Keep additional slots in the private `qrun/` directory so retries need not scan unrelated temporary files. Count jobs in the old numbered files too. Close each probe except the chosen slot, so past peak concurrency cannot exhaust a new caller’s file descriptors.[^qrun]

Only the wrapper holds its slot lock. This prevents commands that close extra file descriptors from releasing it early and persistent children from keeping it after the command exits. Recipes still use `just` directly and can run in parallel. Nested wrappers fail instead of waiting for themselves. `QRUN_ACTIVE` holds the wrapper PID, so a persistent process, such as a tmux server, can queue again after its qrun exits.[^qrun]

A wrapper that leads its job gives the command its own process group and terminal. A SIGKILL to the caller's group, such as a harness timeout, then ends only the wrapper and frees the lock while the command keeps running. The wrapper therefore writes the command's PID, process group, and session into the lock file, and later callers count that slot until the command exits. The orphaned command still runs to completion. The wrapper also passes Ctrl-Z on to its shell, so `fg` resumes the command. Inside another job, such as a script loop, the command stays in the caller's group, so Ctrl-C also stops the caller. The wrapper still forwards a SIGINT or SIGQUIT sent only to its PID when no terminal has the group in the foreground. The command keeps each signal that its caller ignores, so `qrun cmd &` in a script and `nohup qrun cmd` act as they do without qrun.[^qrun]

[^qrun]: `agents/AGENTS.md:63-65`, `zshenv:72-84`, `chezmoi/dot_config/mise/config.toml:81`, `chezmoi/.chezmoidata/codex.yaml:41-55`, `bin/qjust:2`, `bin/qrun:3`, `scripts/qrun.py:41`, `scripts/qrun_capacity.py:20`, `tests/lib/test_qrun.py`, `tests/qrun.bats`.

*Source: qrun implementation and cross-repository process tests · Updated: 2026-12-16 · Supersedes: single-slot rule of 2026-12-14 and flat numbered slots of 2026-12-16*

## Output rules for succinct and clear text (2026-12-06)

`agents/AGENTS.md` § Communication holds one rule for succinct output and Anthropic's text for clear output.
The succinct rule forbids a restated request, step narration, and a closing summary.
The clear text is the `# Communicating clearly` text from Anthropic's guide for Claude Fable 5.2, with one sentence on each line.[^fable-prompting]
It tells the model to write for an intelligent reader who has not seen the tool calls, the reasoning, or the files.
It forbids a term that the model made up during the work, and it asks for STE100 style "mostly".
Two more lines apply the style to comments, commits, and specifications, and exclude code identifiers and quoted material.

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

The text costs 209 tokens more than the doc before PR #1763.
The `agents/AGENTS.md` ceiling rises from 1080 to 1210.
The global Claude and Codex stack ceilings rise from 1650 to 1780, and the Pi stack ceiling rises from 1195 to 1325.
Codex also sets `model_verbosity`; see [[harnesses/codex]].

[^output-rules]: `agents/AGENTS.md` (Communication); `AGENTS.md` (Writing style); `agents/instruction-budgets.toml`.
[^fable-prompting]: Anthropic, “Prompting Claude Fable 5.2.” <https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/prompting-claude-fable-5-2> (fetched 2026-12-06).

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

Sliced Bread has a harness-neutral source at `agents/reference/sliced-bread.md` and a normative live path at `~/.agents/reference/sliced-bread.md`. The agents-doc installer deploys that copy; Claude/Codex instructions and the OMP addendum name the same path.[^shared-reference]

Earlier revisions consolidated numbered rules into behavior and coding-principle sections.
The September 15 rewrite removes numbered-rule duplication.
The older thirteen-rule block remains at `archive/agents-rules.md`; the archive does not deploy.[^rules-archive]

[^shared-reference]: `agents/reference/sliced-bread.md`; `chezmoi/.chezmoiscripts/run_onchange_after_install-agents-doc.sh.tmpl`; `agents/AGENTS.md`; `chezmoi/dot_omp/private_agent/APPEND_SYSTEM.md`
[^rules-archive]: `agents/AGENTS.md`; `archive/agents-rules.md`; `archive/README.md`
