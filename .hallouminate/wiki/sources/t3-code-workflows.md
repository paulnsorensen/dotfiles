# Workflows - T3 Code Docs

T3 Tools' T3 Code documentation page, last verified 2026-12-20, supports the claim that T3 Workflows are durable TypeScript definitions that the T3 server runs, checkpoints step by step, pauses for human approval, and starts from schedules, webhooks, issues, and pull requests.
Canonical source: [Workflows - T3 Code Docs](https://t3.codes/docs/workflows)

## What a T3 Workflow is

T3 Workflows is a Labs feature. A workflow is a durable TypeScript script that chains agents, code steps, schedules, webhooks, issue and pull request triggers, and human approvals. Each completed step is checkpointed, so a restart resumes where the run stopped. The page recommends a scheduled task for one prompt on a timer, and a workflow for a multi-stage pipeline.

Turn the feature on with **Settings → Labs → Workflows**, or with `"workflowsEnabled": true` in `~/.t3/userdata/settings.json` on a headless server. Existing runs pause while the feature is off.

## Defining T3 workflows ahead of time

T3 workflow definitions are files that exist before any run starts.

- Put `.ts` files in `~/.t3/workflows/`, or in the folder that `T3CODE_WORKFLOWS` names. The server watches the folder and hot-reloads valid edits.
- Write a definition with the first-party `t3-workflows` skill in Claude Code or Codex, edit the file directly, or use **Definitions** on the Workflows page.
- `T3`, `Effect`, `Schema`, and `Option` are globals, so a definition needs no imports. A definition calls `workflow(name, { version, payload }, Effect.fn(...))` and uses `step`, `ask`, `stop`, and `title`.
- T3 ignores dot-files and subfolders. Shared helpers go in a subfolder; an edit to a helper reloads the workflows that import it.
- Keep older workflow versions defined while they have unfinished runs. Bump `version` to deploy new steps beside active runs.

## Starting and controlling T3 workflow runs

The CLI starts a run by name: `t3 workflow start <name> --input '<json>' --key <key>`. The key deduplicates starts across retries and version bumps. Other commands list, show, resume, cancel, and signal runs, answer open questions, list webhook paths, and read or write a shared store that persists between runs.

Triggers start runs without a person:

- **Schedules.** `every` runs on an interval. `daily` runs at a local time and skips a run missed by more than 10 minutes while offline.
- **Webhooks.** T3 deduplicates retries by the delivery header, rejects bodies over 1 MiB, and allows 60 runs per minute.
- **Issues and pull requests.** T3 polls about every minute and starts only for items opened after the workflow first loads.

Concurrency uses `concurrency: N` for a whole workflow, or `within("pool", { limit: N }, ...)` for one section.

## T3 workflow agent steps and failures

Each `agent` step runs in a regular T3 thread that the sidebar hides. A step can set its workspace, runtime mode, interaction mode, title, typed `returns` schema, and a linked environment. For delegated work, the agent ends its turn and later calls `t3_submit_output`, bounded by `quiet` and `timeout`.

Failed code steps retry after 5, 20, and 80 minutes. Failed or timed-out agent steps pause for a manual resume. Runs advance only while the server that started them is online.

## Project relevance

The routines repo runs its nine scheduled workflows on this runtime. Dotfiles runs its six saved multi-agent workflows on it too ([[architecture/dotfiles-t3-workflows]]). The comparison with Claude dynamic workflows and ultracode is in [[architecture/workflow-runtime-choice]].

_Source: <https://t3.codes/docs/workflows> · Updated: 2026-12-20_
