# Orchestrate subagents at scale with dynamic workflows - Claude Code Docs

Anthropic's Claude Code documentation page, last verified 2026-12-20, supports the claims that a dynamic workflow run can cost more tokens than conversation, that ultracode adds workflows to every task, and that a workflow run cannot take mid-run input or continue without its session.
Canonical source: [Orchestrate subagents at scale with dynamic workflows - Claude Code Docs](https://code.claude.com/docs/en/workflows)

## Ultracode keyword and session mode

Claude Code has two ultracode opt-ins for dynamic workflows.

- **The keyword.** The word `ultracode` in a typed prompt makes Claude write one Workflow script for that task. A direct request such as "use a workflow" is the same opt-in.
- **Where the keyword works.** It opts in only from typed input: the interactive prompt, an IDE panel, a Remote Control client, or Agent SDK input stamped with origin `human`. It does not start a workflow from `claude -p`, an unstamped Agent SDK prompt, a scheduled task prompt, or a relayed webhook or pull request comment.
- **The session mode.** `/effort ultracode`, `claude --effort ultracode`, or the `ultracode` setting makes Claude plan a workflow for each substantive task. One request can become several workflows. The page says each request then "uses more tokens and takes longer", and a subscription reaches its session or weekly limit sooner.
- **Checks that ultracode turns off.** With ultracode on, the `Large workflow` warning does not appear, the concurrent sub-agent limit is not enforced for Agent-tool sub-agents, and auto mode does not ask to approve the first workflow launch.

## Dynamic workflow cost

The page states that a workflow "can use meaningfully more tokens than working through the same task in conversation". Runs count toward plan usage and rate limits. The `Large workflow` warning appears above 25 agents or a projected 1.5 million tokens. The warning is advisory and does not stop the run. An agent runs on the session model unless the script names a model for its stage.

## Dynamic workflow runtime limits

The Workflow runtime applies these limits to every script:

- No mid-run user input. A run pauses only for agent permission prompts and a usage-limit wait. For sign-off between stages, run each stage as its own workflow.
- No direct filesystem or shell access from the script, and no `import()`. Agents read, write, and run commands.
- Up to 16 concurrent agents by default. `CLAUDE_CODE_WORKFLOW_MAX_CONCURRENT_AGENTS` accepts 1 to 256.
- Up to 4,096 items in one `parallel()` or `pipeline()` call, and 1,000 `agent()` calls per run.
- Sibling agents share a prompt-cache prefix when the model, effort, agent type, tools, output schema, and working directory match. The workflow agent cache holds five minutes by default.

## Dynamic workflow resume and durability

A resumed run replays saved results until the first agent whose prompt changed. That agent and every later agent run again. When the session is backgrounded or exits, the run does not continue on its own. It continues only when Claude relaunches it with a `Workflow` call. A run pauses at a usage limit only in an interactive subscription session. It does not pause in `claude -p`, the Agent SDK, a background session, or a scheduled task session.

## Project relevance

This repo kept saved workflow scripts in `claude/workflows/` until 2026-12-20; see [[architecture/saved-workflows]]. They now run as T3 Workflows ([[architecture/dotfiles-t3-workflows]]). The comparison with T3 Workflows is in [[architecture/workflow-runtime-choice]].

_Source: <https://code.claude.com/docs/en/workflows> · Updated: 2026-12-20_
