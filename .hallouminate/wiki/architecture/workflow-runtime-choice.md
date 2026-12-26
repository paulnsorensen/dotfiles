# Workflow runtime choice: ultracode, saved Claude workflows, or T3 Workflows

Ultracode is not the token-efficient option. It buys wall-clock speed with parallel agents, and it costs more tokens than working in conversation. T3 Workflows do not cost less per agent. The T3 routines are cheap because almost all of their steps are plain code. Choose the runtime by the job: T3 Workflows for saved multi-agent jobs, scheduled or interactive, and the `ultracode` keyword only for a large one-off task. Keep `/effort ultracode` off as a session default. The evidence comes from a research run on 2026-12-20 that read both vendor pages and the local run records. On the same day, the user moved the six saved Claude workflows to T3 ([[architecture/dotfiles-t3-workflows]]).

## What ultracode does in Claude Code

Ultracode is Claude Code's opt-in for dynamic workflows. [[sources/claude-code-dynamic-workflows]] documents two forms.[^claude]

- The `ultracode` keyword in a typed prompt makes Claude write one Workflow script for that task. The keyword does not opt in from `claude -p`, a scheduled task prompt, or a relayed webhook.
- `/effort ultracode` makes Claude plan a workflow for every substantive task. The docs say each request then "uses more tokens and takes longer", and a subscription reaches its limit sooner.
- With ultracode on, Claude Code drops the `Large workflow` warning, the concurrent sub-agent limit, and the first-launch approval in auto mode.

A single workflow run "can use meaningfully more tokens than working through the same task in conversation".[^claude] Its gains are speed and context: up to 16 agents run at once, intermediate results stay out of the parent context, and siblings share a cached prompt prefix. A 2026-10-15 study of local transcripts measured that shared prefix at only about 7.2k tokens per sibling.

## Runtime differences between Claude workflows and T3 Workflows

The runtime decides the choice more than the token rate does. A T3 Workflow checkpoints each step on the T3 server and resumes after a server restart. A Claude dynamic workflow stops with its session. The Claude facts come from [[sources/claude-code-dynamic-workflows]]; the T3 facts come from [[sources/t3-code-workflows]].[^claude][^t3]

| Property | Claude dynamic workflow (ultracode or saved script) | T3 Workflow |
|---|---|---|
| Where it runs | Inside one Claude Code session | On the T3 server, apart from any chat |
| Mid-run human approval | No. Each stage needs its own run | Yes, with `ask` |
| Survives the session or a restart | No. Claude must relaunch it; completed agents replay | Yes. Each step is checkpointed |
| Starts without a person | No. The keyword is ignored in `-p`, scheduled, and webhook prompts | Yes. Schedules, webhooks, issues, and pull requests |
| Code in the orchestrator | No shell, filesystem, or `import()`; MCP tools are undefined in script scope | Yes. Code steps run ordinary TypeScript |
| Parallel agents | Up to 16 by default, with a shared cache prefix | Concurrency caps and pools; each agent step is a full thread |
| Providers | Claude only | Claude or Codex, chosen per agent step |

Milknado recorded the MCP limit when it built, and later removed, an in-session Workflow backend.

## Measured local cost and step mix

Local records from 2026-12-20 show where the tokens go.

- **T3 Workflows.** `~/.t3/userdata/statev2.sqlite` holds 216 runs from 2026-12-11 to 2026-12-20, with 2,485 steps. Of these, 2,216 are code steps (89.1%), 216 are queue steps, 12 are waits, and 41 are agent steps (1.6%). The `green-harvest`, `triage-fix`, and `wiki-harvest` writers have no agent steps. Their judgment is a tool-free Sonnet call to the host `claude`, which T3 does not meter.
- **Claude workflows.** Nine run records in `~/.claude/projects/*/*/workflows/wf_*.json`, all move-my-cheese from 2026-11-22 to 2026-11-29, used 8,511,243 tokens. The median run used 123,473 tokens. The largest used 4,515,289 tokens with 77 agents over 128 minutes. [[architecture/saved-workflows]] records the earlier October run counts.

Two limits apply to these numbers. T3 stores only per-turn context snapshots, not total tokens, so no equal-task comparison exists. All 216 T3 runs show `completed`, but the routines wiki warns that T3 can mark a launch successful when the work did not run.

## Which runtime fits which job

The evidence supports this split.

1. **Scheduled, unattended work.** Use T3 Workflows. The routines repo moved its scheduled work from Claude Workflow scripts to nine native T3 workflows on crabbot. The main token lever is to move more decisions into code steps.
2. **Saved multi-agent jobs that a person starts.** Use T3 Workflows too. The research run first kept the saved Claude workflows for these jobs. The user then moved all six (move-my-cheese, age-fanout, brie-ground, deep-research, triage-sweep, hill-climb-threads) to T3 on 2026-12-20. A T3 run asks for approval in the run and survives a restart, and move-my-cheese had lost most of its runs to approval round trips. The cost is a full Claude thread per agent step. [[architecture/dotfiles-t3-workflows]] records the port.
3. **Everyday sessions.** Keep `/effort ultracode` off. Use the keyword only for a large one-off task that benefits from fan-out.

Open question: should frequent T3 agent steps use Codex to spread usage across two subscriptions?

## Pre-defined T3 workflows in this setup

T3 workflows are pre-defined by design. The server loads `.ts` definitions from `~/.t3/workflows/` and hot-reloads edits, and a run starts by name, schedule, webhook, issue, or pull request.[^t3]

- Dotfiles turns the feature on for Linux and macOS. The shared settings in `chezmoi/.chezmoidata/t3.yaml` set `workflowsEnabled: true`; see [[architecture/t3-server-settings]].
- Dotfiles manages `~/.t3/workflows/dotfiles.ts` and `~/.t3/workflows/dotfiles/` from `chezmoi/dot_t3/workflows/`. These hold the six moved Claude workflows ([[architecture/dotfiles-t3-workflows]]).
- The routines installer writes small versioned files, such as `~/.t3/workflows/local-routines-v8.ts:2`, that import a pinned release under `~/.local/share/routines/releases/`.
- The T3 docs require older versions to stay defined while they have unfinished runs.[^t3] An `exact_` chezmoi target deletes files that its source does not list, so it would remove those versions. So `chezmoi/dot_t3/workflows/` is a plain directory, not an `exact_` one.

[^claude]: [[sources/claude-code-dynamic-workflows]]; <https://code.claude.com/docs/en/workflows>, fetched 2026-12-20.
[^t3]: [[sources/t3-code-workflows]]; <https://t3.codes/docs/workflows>, fetched 2026-12-20.

_Source: research run `ultracode-versus-t3-workflows-comparison` (2026-12-20): both vendor pages, local T3 and Claude run records, the routines release wiki, and the milknado workflow-executor decision · Updated: 2026-12-20_
